// SPDX-License-Identifier: MIT
// 68000 bus master engine — phase 2.
//
// Runs in the PLL (clk16 x 61/16) domain; bus-facing state advances on
// tick16 / tick16h, one pulse per bus-clock edge (see the timing notes).
//
// Phase-2 additions:
//  - posted-write command FIFO (64 deep, BRAM): the Pi can fire-and-forget
//    write cycles; reads still poll busy.  cmd_full/cmd_ovf exported.
//  - snoop FIFO in BRAM, SNOOP_AW deep (default 512), with sticky overflow;
//    the address range of dropped records is reported down the stream for
//    the Pi to re-read, and sequential records carry a continuation flag.
//  - vpa_flag: the last completed cycle terminated via VPA/E (autovector
//    hint for IACK); cleared when the next command starts.
//  - berr/timeout flags are sticky, cleared by flags_clr (REG3 bit2).
//  - sequential read prefetch: a read command with pf=1 delivers its data
//    through an 8-word FIFO (pf_head/pf_pop) instead of rdata and, while
//    the bus is otherwise idle, keeps reading the following words into the
//    FIFO on its own ("speculative" cycles).  The Pi then fetches a run of
//    consecutive words with STATUS/DATA reads only.  The stream stops at a
//    64KB boundary (never runs from VRAM into the I/O area), on any bus
//    fault (silently: the fault reappears if the Pi really reads there),
//    on a bus request (fetching stops, buffered words stay readable) and
//    is flushed by the next command from the Pi.
//  - bus-clock-synchronous outputs (docs 57): every bus output leaves the
//    FPGA through an SB_IO output register clocked by the bus clock itself
//    (vmpu68_top), so its position on the bus no longer depends on the
//    61/16 PLL phase.  The FSM decides each value on the tick half a bus
//    clock before the edge that captures it.
`default_nettype none

module bus_engine #(parameter SNOOP_AW = 9) (
    input  wire        clk,
    input  wire        tick16,
    input  wire        tick16h,     // same, half a bus clock later (falling edge phase)
    input  wire        slow,        // REG3 bit12: rd5 (5-clock reads) until configuration register 1 is written
    input  wire [1:0]  wr_setup,    // REG3 bit15:14: extra bus clocks (ticks) of write-data setup before AS,
                                    // WEN3 -> RDW x n -> ADDR.  At a 16 MHz bus clock main RAM lost about 1 in
                                    // 2000 words (2.6% of $FFFF words) written right after the bus had floated:
                                    // the DRAM sampled the data before the many rising lines had settled.
                                    // One extra tick cut that 100x, two make it zero (docs 27.13).

    // command entry (one pulse per REG2 write)
    input  wire        start,
    input  wire [23:1] addr,
    input  wire        a0,
    input  wire [15:0] wdata,
    input  wire        rw,          // 1 = read
    input  wire        word,
    input  wire [2:0]  fc,
    input  wire        pf,          // read: deliver via the prefetch FIFO and stream on
    output reg  [15:0] rdata,
    output wire        busy,
    output wire        pf_active,   // stream still fetching
    output wire [3:0]  pf_count,    // words in the prefetch FIFO (0..8)
    output wire [15:0] pf_head,
    input  wire        pf_pop,
    output reg         berr_flag,
    output reg         timeout_flag,
    output reg         vpa_flag,
    output wire        cmd_full,
    output wire        cmd_ovf,
    input  wire        flags_clr,

    // 68000 bus — outputs (valid when own=1) and input taps
    output reg         own,
    output reg  [23:1] la_o,
    output reg         as_n_r,       // strobes, DDR: *_r = after the rising edge, *_f = after the falling edge
    output reg         as_n_f,
    output reg         uds_n_r,
    output reg         uds_n_f,
    output reg         lds_n_r,
    output reg         lds_n_f,
    output reg         rw_o,
    output reg  [2:0]  fc_o,
    input  wire [23:1] la_i,
    input  wire [2:0]  fc_i,          // snoop diagnostics only
    input  wire        as_n_i,
    input  wire        uds_n_i,
    input  wire        lds_n_i,
    input  wire        rw_i,

    output reg  [15:0] ld_o,       // (combinational: main engine or slave path)
    output reg         ld_drive,
    input  wire [15:0] ld_i,

    input  wire        dtack_n,
    input  wire        berr_n,
    input  wire        vpa_n,
    input  wire        br_n,
    input  wire        bgack_n,
    output reg         bg_n,

    output reg         vma_req,
    input  wire        vma_done,

    output wire        buf_d_dir,
    output wire        buf_d_oe_n,
    output wire        buf_a_dir,
    output wire        buf_a_oe_n,

    // snoop FIFO read side
    output wire        snoop_avail,
    output wire [47:0] snoop_rec,
    input  wire        snoop_pop,
    output wire        snoop_ovf,
    input  wire        snoop_rst,

    // ---- PSRAM window (core 2.1) and the riser 2.0 passive mode ----
    // Cycles whose address block (64 KB) is in [ps_base, ps_top) go to the
    // PSRAM instead of the X68000 bus: the Pi's own commands (and prefetch
    // streams) through an internal path, and - with ps_slave - other
    // masters' cycles (DMAC, a real 68000 on the riser) answered as a bus
    // slave with DTACK (open-drain, dtack_drv) and read data.  The PSRAM
    // byte address is the bus address (the window never maps below 2 MB on
    // a real machine, so the first blocks of the chip simply stay unused).
    input  wire        ps_en,
    input  wire [7:0]  ps_base,
    input  wire [7:0]  ps_top,
    input  wire        ps_slave,
    input  wire        passive,     // never drive the bus or grant it: a real CPU runs (riser 2.0)
    input  wire        dtack_test,  // hold the DTACK driver on while we own the bus (driver self test / EXDTACK wire test, see pi_if)
    input  wire [2:0]  dbg_sel,     // slave-path debug page (see pi_if); dbg_clr clears the counters
    input  wire        dbg_clr,
    output reg  [7:0]  dbg_byte,
    output wire        dtack_drv,
    output wire        ps_req,
    output wire        ps_we,
    output wire        ps_two,      // read 2 words (slave read-ahead)
    output wire [4:0]  ps_len,      // read burst length (words) for the Pi path
    output wire        ps_wnext,    // append ps_wdata to the open write frame
    input  wire        ps_wmore,    // the open write frame takes another word
    input  wire        ps_wtaken,   // the appended word was taken
    input  wire        ps_rvalid,   // a word of a read burst: ps_rword
    input  wire [15:0] ps_rword,
    output wire [23:0] ps_addr,
    output wire [15:0] ps_wdata,
    output wire [1:0]  ps_be,
    input  wire [15:0] ps_rdata,
    input  wire [15:0] ps_rdata2,
    input  wire [2:0]  ps_fst,      // controller frame state (debug page 1)
    input  wire        ps_ack,
    input  wire        ps_busy
);

    // Buffer turnaround rule: DIR may only change while the buffer's OE is
    // inactive, so the 8T245 and the FPGA never drive the same line at once
    // (a ns-scale contention that simulation cannot show, but real hardware
    // dissipates).  All four controls are sequenced registers.
    reg a_dir, a_oe_n, d_dir, d_oe_n;
    assign buf_a_dir  = a_dir;
    assign buf_a_oe_n = a_oe_n;

    // ---- input synchronizers (fast domain: ~30ns latency) ----
    wire dtack_s, berr_s, vpa_s, br_s, bgack_s;
    sync2 s0 (.clk(clk), .d(~dtack_n), .q(dtack_s));
    sync2 s1 (.clk(clk), .d(~berr_n),  .q(berr_s));
    sync2 s2 (.clk(clk), .d(~vpa_n),   .q(vpa_s));
    sync2 s3 (.clk(clk), .d(~br_n),    .q(br_s));
    sync2 s4 (.clk(clk), .d(~bgack_n), .q(bgack_s));

    // ---- posted command FIFO ----
    // Each entry records whether BR was already asserted when the Pi posted
    // it (abr).  Commands posted before a bus request are "already executed"
    // from the CPU's point of view and land before the grant; commands the
    // Pi ran ahead and posted while the request was pending wait behind it,
    // as they would have on a 68000 that grants between any two cycles.
    // Without this a run of posted writes held BR off for the whole run
    // (20-60us) and a cycle-steal FDC DMA overran (one byte per 16us).
    localparam CW = 1 + 1 + 23 + 1 + 16 + 1 + 1 + 3;   // 47
    wire [CW-1:0] cmd_head;
    wire cmd_rdy;
    reg  cmd_pop;
    fwft_fifo #(.AW(6), .DW(CW), .AFULL_MARGIN(1)) u_cmdq (
        .clk(clk), .push(start), .din({br_s, pf, addr, a0, wdata, rw, word, fc}),
        .pop(cmd_pop), .head(cmd_head), .rdy(cmd_rdy),
        .full(cmd_full), .afull(), .ovf(cmd_ovf), .ovf_clr(flags_clr)
    );
    wire        c_abr   = cmd_head[46];
    wire        c_pf    = cmd_head[45];
    wire [23:1] c_addr  = cmd_head[44:22];
    wire        c_a0    = cmd_head[21];
    wire [15:0] c_wdata = cmd_head[20:5];
    wire        c_rw    = cmd_head[4];
    wire        c_word  = cmd_head[3];
    wire [2:0]  c_fc    = cmd_head[2:0];

    localparam ST_IDLE   = 4'd0,
               ST_ADDR   = 4'd1,
               ST_WSETUP = 4'd2,
               ST_WEN    = 4'd3,
               ST_STROBE = 4'd4,    // (write) DS, a bus clock after AS
               ST_WAIT   = 4'd5,
               ST_VPA    = 4'd6,
               ST_END    = 4'd7,
               ST_WEN2   = 4'd8,
               ST_GISO   = 4'd9,
               ST_GRANT  = 4'd10,
               ST_GRUN   = 4'd11,
               ST_UNGISO = 4'd12,
               ST_WEN3   = 4'd13,
               ST_RDW    = 4'd14,   // idle tick(s) before AS: rd5 for reads, wr_setup for writes
               ST_PS     = 5'd15,   // a Pi command served from the PSRAM (no bus cycle)
               ST_PASSIVE = 5'd16;  // riser 2.0: a real CPU owns the bus; we only snoop and serve the window

    reg [4:0]  st = ST_IDLE;
    reg [11:0] wdog;
    reg [11:0] ps_wd = 12'd0;         // ST_PS ack watchdog
    reg [1:0]  pre_cnt;               // WPRE ticks left (wr_setup)
    reg        p_a0; reg [15:0] p_wdata;
    reg        p_rw, p_word;
    reg        p_pf;                 // current cycle: the pf read command itself
    reg        p_spec = 1'b0;        // current cycle: a speculative stream fetch
    reg        p_bad;                // current cycle ended without data (berr/timeout/VPA)

    // ---- prefetch stream + FIFO (8 x 16, flops) ----
    reg        pf_run = 1'b0;
    reg [23:1] pf_a;                 // next word to fetch
    reg [2:0]  pf_fc;
    reg [15:0] pf_q [0:7];
    reg [3:0]  pf_wp = 4'd0, pf_rp = 4'd0;
    wire [3:0] pf_cnt = pf_wp - pf_rp;
    assign pf_active = pf_run;
    assign pf_count  = pf_cnt;
    assign pf_head   = pf_q[pf_rp[2:0]];

    // ---- bus timing (docs 57) ----
    // Every bus output leaves the FPGA through an SB_IO output register that
    // is clocked by the bus clock itself (vmpu68_top).  Address, FC, R/W and
    // data are registered on the RISING edge; AS/UDS/LDS use the DDR output,
    // *_r being what the pin shows after a rising edge and *_f after a
    // falling edge, so a strobe is asserted at a rising edge (a 68000's
    // S2/S4) and released at a falling edge (S7).  The bus sees every change
    // ~10 ns after the edge (IO register clock-to-out + the 8T245) at a fixed
    // position: the 61/16 sampling jitter of the ticks (docs 56.13) no
    // longer reaches the bus.  The X68000 samples address, data and AS right
    // after a falling edge and right before a rising edge (docs 57: the
    // variants that changed them there lost whole words), hence the rising
    // edge for the address group.
    // A tick's FSM update lands within about -7..+9 ns of the bus-clock edge
    // it was detected from (the edge sampled on a clk negedge, two clk
    // stages, the clock input path): tick16 at the rising edge, tick16h at
    // the falling edge.  A value decided on tick16h is therefore captured by
    // the RISING-edge registers (address group, *_r) and a value decided on
    // tick16 by the FALLING-edge registers (*_f): 30 ns minus 9 minus the
    // routing of setup, and the capture can never race the decision.
    // IDLE/END/RDW/ADDR/STROBE advance on tick16h, WSETUP/WAIT/VPA and the
    // grant states on tick16.  Between the decisions each strobe register
    // follows the other one (see the FSM), so a value asserted at a rising
    // edge stays asserted through the next falling edge and a release at a
    // falling edge holds through the next rising edge.
    //
    // Read, 0 wait states (F_n = falling edge n, R_n+1 = the rising edge after it):
    //   F_0  IDLE/END : address, FC, R/W decided            -> bus R_1 + 10 ns
    //   F_1  ADDR     : AS, UDS, LDS (*_r) decided          -> bus R_2 + 10 (a 68000's S2)
    //   R_2  WAIT     : (*_f follow: the strobes stay on through F_2)
    //   R_3  WAIT     : the board has just seen AS: no DTACK yet
    //   R_4  WAIT     : dtack_s (DTACK as of ~F_3, the end of the 68000's S4):
    //                   strobes released (*_f) -> bus F_4 + 10 (S7)
    //   F_4  END      : read data latched (ld_q1 = the bus ~16 ns before the
    //                   update, the strobes still asserted: S6/S7); the next
    //                   command dispatched: address R_5 + 10 (half a clock
    //                   after the strobes went up), AS R_6 + 10: 4 clocks
    //                   AS-to-AS, AS low 2.5 and high 1.5 clocks, the address
    //                   a clock ahead of AS.  rd5 inserts an idle tick (RDW)
    //                   before ADDR: 5 clocks.
    // Write: IDLE/END (F_0) also loads the data register (bus R_1 + 10 once
    // the D buffer drives); WSETUP (R_1): when the buffer already drives
    // (write after write) straight on to ADDR at F_1 (AS R_2 + 10); when it
    // was receiving, the turnaround at clk rate (OE off, DIR + drive, [the
    // device has let go], OE on ~R_1 + 50) runs past F_1, so ADDR is at F_2
    // (AS R_3 + 10: a clock of data setup on the bus).  Then STROBE a clock
    // later (DS at the next rising edge + 10, S4), WAIT from the following
    // tick16, DTACK two clocks after AS, strobes released at the falling
    // edge + 10, END at that falling edge: the next write's data replaces the
    // data at the next rising edge + 10 (half a clock of hold); otherwise the
    // data is released a clock later (rel_req, below).  wr_setup adds idle
    // ticks (RDW) before ADDR.
    // Configuration register 1 (a CPU-space write, see dispatch): bit 0 =
    // rd5; until written rd5 = slow.  Register 0 (the output delay of FPGA
    // 1.0.1) is accepted and ignored.
    reg [15:0] ld_q1;
    always @(posedge clk) ld_q1 <= ld_i;

    reg         cfg_valid = 1'b0, cfg_rd5 = 1'b0;
    wire        rd5 = cfg_valid ? cfg_rd5 : slow;

    wire exec_busy = (st == ST_ADDR) || (st == ST_RDW) || (st == ST_WSETUP) || (st == ST_WEN) || (st == ST_WEN2) ||
                     (st == ST_WEN3) || (st == ST_STROBE) || (st == ST_WAIT) || (st == ST_VPA) ||
                     (st == ST_END) || (st == ST_PS);
    // address/FC/R/W/data are captured at the rising edge, so they are
    // decided on tick16h together with the rising-edge strobe values
    // (IDLE/END/ADDR/STROBE/RDW); the falling-edge strobe release and the
    // buffer turnaround run on tick16 (WAIT/VPA/WSETUP).
    wire h_st    = (st == ST_IDLE) || (st == ST_END) || (st == ST_ADDR) || (st == ST_STROBE) ||
                   (st == ST_RDW);                                           // tick16h
    wire fast_st = (st == ST_WEN) || (st == ST_WEN2) || (st == ST_WEN3) ||  // D-buffer turnaround, clk rate
                   (st == ST_PS) || (st == ST_PASSIVE);                       // PSRAM access, passive mode
    wire adv     = h_st ? tick16h : (fast_st ? 1'b1 : tick16);              // tick16: WSETUP, WAIT, VPA, grant
    // speculative fetches are not "busy" for the Pi: it waits on pf_count
    assign busy = cmd_rdy || (exec_busy && !p_spec) || start;

    // Data-buffer release after a write (the old END2/END3), beside the FSM so
    // that a following read's ADDR is not held up: at the tick16h a bus clock
    // after the strobes were negated (a clock of data hold) OE off, a clk
    // later DIR back and the FPGA's drive off, a clk later OE on (bus -> FPGA).
    reg         rel_req = 1'b0;
    reg  [1:0]  rel = 2'd0;
    wire        rel_busy = rel_req || (rel != 2'd0);

    // while another master owns the bus the slave path (below) controls the
    // D buffer: it has to drive read data from the PSRAM onto the bus
    reg sl_dir = 1'b0, sl_oe_n = 1'b0, sl_drive = 1'b0;
    reg [15:0] sl_ld;
    reg [15:0] ld_o_m;
    reg        ld_drive_m;
    assign buf_d_dir  = own ? d_dir  : sl_dir;
    assign buf_d_oe_n = own ? d_oe_n : sl_oe_n;
    always @* begin
        ld_o     = own ? ld_o_m     : sl_ld;
        ld_drive = own ? ld_drive_m : sl_drive;
    end

    // PSRAM request: from the main engine while it owns the bus, from the
    // slave path otherwise (two register sets, one driver per block)
    reg        ps_req_m = 1'b0, ps_we_m = 1'b0, ps_req_s = 1'b0, ps_we_s = 1'b0, ps_two_s = 1'b0;
    reg [4:0]  ps_len_m = 5'd1;
    reg        ps_wnext_m = 1'b0;
    // Pi-path bursts (2.0): a streamed read fetches up to 8 words (the FIFO's
    // room) inside one 32-byte block in one frame; a word write keeps its
    // frame open and takes the next commands while they continue the block.
    reg [23:1] wb_addr = 23'd0;      // last word written in the open frame
    reg [23:1] wb_next = 23'd0;      // = wb_addr + 1 (registered: no adder in the compare)
    reg [2:0]  wb_st = 3'd0;         // 0: may offer, 1/3: offered (ps_wtaken comes two clocks later), 2/4/5: popped (the head and cont_ok settle)
    reg        cont_ok = 1'b0;       // registered: the FIFO head continues the open write frame (next word, same 32-byte block)
    reg [3:0]  ps_nw = 4'd0;         // words received in the current read frame
    wire [4:0] spec_rem  = blk_rem8(pf_a[4:1]);                     // speculative burst: to the block end, into the FIFO's room
    wire [4:0] spec_room = 5'd8 - {1'b0, pf_cnt};
    wire [4:0] spec_len  = (spec_rem < spec_room) ? spec_rem : spec_room;
    wire [4:0] pf_len_c  = blk_rem8(c_addr[4:1]);                   // the head's streamed read: to the block end
    reg        wb_init = 1'b0;       // first clock of a write frame: derive wb_next
    reg [23:0] ps_addr_m = 24'd0, ps_addr_s = 24'd0;
    reg [15:0] ps_wdata_m = 16'd0, ps_wdata_s = 16'd0;
    reg [1:0]  ps_be_m = 2'b00, ps_be_s = 2'b00;
    // (the controller latches the fields with the request pulse; the two
    // never pulse together: the engine only asks while the slave path is idle)
    assign ps_req   = ps_req_m | ps_req_s;
    assign ps_two   = !ps_req_m && ps_two_s;
    assign ps_len   = ps_req_m ? ps_len_m : 5'd0;          // (slave requests use `two`)
    assign ps_wnext = ps_wnext_m;
    assign ps_we    = ps_req_m ? ps_we_m    : ps_we_s;
    assign ps_addr  = ps_req_m ? ps_addr_m  : ps_addr_s;
    assign ps_wdata = (ps_req_m | ps_wnext_m) ? ps_wdata_m : ps_wdata_s;   // the engine's word also while it continues its frame
    assign ps_be    = ps_req_m ? ps_be_m    : ps_be_s;

    // PSRAM window test, on the 64 KB block number
    // words from a word index (A4..A1) to the end of its 32-byte block, 8 at most
    function [4:0] blk_rem8(input [3:0] idx);
        case (idx)
        4'd9:  blk_rem8 = 5'd7;
        4'd10: blk_rem8 = 5'd6;
        4'd11: blk_rem8 = 5'd5;
        4'd12: blk_rem8 = 5'd4;
        4'd13: blk_rem8 = 5'd3;
        4'd14: blk_rem8 = 5'd2;
        4'd15: blk_rem8 = 5'd1;
        default: blk_rem8 = 5'd8;
        endcase
    endfunction
    function hit(input [7:0] blk);
        hit = ps_en && (blk >= ps_base) && (blk < ps_top);
    endfunction

    reg dtack_drv_r;                 // the slave path's DTACK (dtack_drv also carries the self test)
    // ---- slave-path counters (console sld; selecting page 7 clears them) ----
    reg [3:0]  dbg_gone = 4'd0;                        // AS negated before our DTACK (the master ended the cycle without us)
    reg [2:0]  as_hi_cnt = 3'd0;                       // consecutive clocks with AS negated while another master owns the bus (saturates at 7)
    reg [3:0]  dbg_as1 = 4'd0;                         // AS negated for 1-2 clocks only: a glitch (a real negation lasts >= 1.5 bus clocks)
    reg [7:0]  dbg_dt8 = 8'd0;                         // DTACKs given
    reg        dbg_dt_prev = 1'b0;
    reg         snoop_push;         // declared before the initial block below (iverilog needs declaration before use)
    initial begin
        own = 1'b1; bg_n = 1'b1;
        as_n_r = 1'b1; uds_n_r = 1'b1; lds_n_r = 1'b1; as_n_f = 1'b1; uds_n_f = 1'b1; lds_n_f = 1'b1; rw_o = 1'b1;
        la_o = 23'd0; fc_o = 3'd0; ld_o_m = 16'd0;
        ld_drive_m = 1'b0; vma_req = 1'b0; cmd_pop = 1'b0; snoop_push = 1'b0;
        dtack_drv_r = 1'b0; dbg_byte = 8'h00;
        berr_flag = 1'b0; timeout_flag = 1'b0; vpa_flag = 1'b0;
        a_dir = 1'b1; a_oe_n = 1'b0; d_dir = 1'b0; d_oe_n = 1'b0;
    end

    // ---- snoop FIFO ----
    reg  [47:0] snoop_din;
    wire snoop_afull, snoop_full, snq_rdy, snq_pop;
    wire [47:0] snq_rec;
    // grant DMA only with room for a whole burst (X68000 DMAC bursts a
    // sector = 256+ words while it holds BGACK): 1024 entries, 768 free
    fwft_fifo #(.AW(SNOOP_AW), .DW(48), .AFULL_MARGIN(768)) u_snq (
        .clk(clk), .push(snoop_push), .din(snoop_din),
        .pop(snq_pop), .head(snq_rec), .rdy(snq_rdy),
        .full(snoop_full), .afull(snoop_afull), .ovf(snoop_ovf), .ovf_clr(snoop_rst)
    );

    // Overflow repair.  A memory-to-memory DMA burst writes a word every
    // ~0.8us for as long as it likes; the Pi drains a record in ~1us at
    // best and not at all while its own bus cycle waits behind the burst,
    // so the FIFO can fill and records are lost - a stale word in the
    // shadow, found much later, if ever.  Rather than pretend, the engine
    // keeps the address range [ovf_lo, ovf_hi] of everything it dropped
    // and, once the FIFO has been emptied, hands the range down the same
    // stream as two "range" records (no data strobes, n = 1 for the low
    // bound, n = 2 for the high one; a real record always has a strobe and
    // n = 3).  The Pi then re-reads that range from the real RAM.  The
    // range is latched into pres_* for the two reads so a drop in between
    // cannot tear it; drops during the presentation start a new range.
    wire        snoop_drop = snoop_push & snoop_full;   // what the FIFO refuses
    wire [23:1] drop_a     = snoop_din[43:21];
    reg         rng_valid = 1'b0;
    reg  [23:1] rng_lo, rng_hi;
    reg         pres_valid = 1'b0, pres_ph = 1'b0;
    reg  [23:1] pres_lo, pres_hi;
    always @(posedge clk) begin
        if (!pres_valid && rng_valid && !snq_rdy) begin
            pres_valid <= 1'b1; pres_ph <= 1'b0;
            pres_lo <= rng_lo; pres_hi <= rng_hi;
            rng_valid <= 1'b0;
        end else if (pres_valid && snoop_pop) begin
            if (!pres_ph) pres_ph <= 1'b1;
            else          pres_valid <= 1'b0;
        end
        if (snoop_drop) begin
            rng_valid <= 1'b1;
            if (!rng_valid || drop_a < rng_lo) rng_lo <= drop_a;
            if (!rng_valid || drop_a > rng_hi) rng_hi <= drop_a;
        end
        if (snoop_rst) begin
            rng_valid <= 1'b0; pres_valid <= 1'b0;
        end
    end
    assign snq_pop = snoop_pop & ~pres_valid;
    assign snoop_avail = pres_valid | snq_rdy;
    assign snoop_rec   = pres_valid ? {4'b0000, (pres_ph ? pres_hi : pres_lo), 3'b000, pres_ph, ~pres_ph, 16'h0000}
                                    : snq_rec;
    // ({cont, rw, uds, lds, A23:1, fc, n[1:0], data}: n = 01 lo / 10 hi)

    // Continuation flag (record bit 47): the record's address is the
    // previous pushed record's + 2 and it is a word write.  The Pi then
    // skips the LO read (2 register reads per record instead of 3 - a
    // sequential burst is drained faster than the DMAC writes it).  A
    // dropped record breaks the chain so the next one carries a full
    // address again; so does a stream reset.
    reg         last_ok = 1'b0;
    reg  [23:1] last_a;
    always @(posedge clk) begin
        if (snoop_push) begin
            last_a  <= snoop_din[43:21];
            last_ok <= 1'b1;
        end
        if (snoop_drop || snoop_rst) last_ok <= 1'b0;
    end
    reg [47:0] snoop_hold;          // (declared here: used by snoop_cont before the capture block)
    wire snoop_cont = last_ok && snoop_hold[45] && snoop_hold[44] &&
                      (snoop_hold[43:21] == last_a + 23'd1);

    // Snoop capture runs at clk rate, NOT on tick16: a DMAC in single-
    // address (device->memory) burst mode issues back-to-back write cycles
    // whose AS-high gap (~1 bus clock minus the DMAC's AS delays) can fall
    // entirely between two ticks; a tick-based "AS went high" test then
    // merges two cycles into one record and the shadow loses a word.
    //
    // Every decision is taken on 2-stage synchronised control lines: with
    // several flops sampling the raw AS/strobes/R/W, a transition landing
    // in the sampling window is seen by some flops and not others, which
    // showed up as a phase-periodic (61/16 clock beat) loss of ~4% of the
    // records plus read cycles logged as writes.  Address/data ride a
    // pipeline aligned with the synchronised controls; the record takes
    // the sample one clock BEFORE the last in-cycle one (26ns clear of the
    // strobe negation, where the master may drop the data with 0ns hold)
    // and R/W from the FIRST in-cycle sample (a 68000-class master drives
    // R/W a bus clock before the write strobes and may return it high
    // together with them).
    reg [2:0] as_s = 3'b111, uds_s = 3'b111, lds_s = 3'b111, rw_s = 3'b111;
    reg [47:0] smp_p1, smp_p2, smp_p3;       // raw samples, p3 aligned with *_s[2]
    always @(posedge clk) begin
        as_s  <= {as_s[1:0],  as_n_i};
        uds_s <= {uds_s[1:0], uds_n_i};
        lds_s <= {lds_s[1:0], lds_n_i};
        rw_s  <= {rw_s[1:0],  rw_i};
        smp_p1 <= {2'b00, ~uds_n_i, ~lds_n_i, la_i, fc_i, 2'b00, ld_i};
        smp_p2 <= smp_p1;
        smp_p3 <= smp_p2;
    end
    wire cyc_s    = ~as_s[1] & ~(uds_s[1] & lds_s[1]);   // strobed cycle, synchronised
    wire cyc_prev = ~as_s[2] & ~(uds_s[2] & lds_s[2]);
    wire cyc_end  = cyc_prev & ~cyc_s;
    reg        snoop_wr;
    reg [1:0]  cyc_n;                                   // in-cycle samples - 1, saturating
    always @(posedge clk) begin
        if (cyc_s && !cyc_prev) snoop_wr <= ~rw_s[1];   // first in-cycle sample
        if (cyc_s) snoop_hold <= smp_p3;                // one clock behind *_s[1]
        if (cyc_s) cyc_n <= cyc_prev ? cyc_n + {1'b0, cyc_n != 2'd3} : 2'd0;
    end
    // (GRANT+BGACK covers the DMAC's first cycle before the tick-paced FSM
    // has reached GRUN)
    wire snooping  = (st == ST_GRUN) || (st == ST_GRANT && bgack_s) || (st == ST_PASSIVE);
    // A cycle seen while another master owns the bus is "armed" and pushed
    // at its end even if the FSM has already left GRUN by then: the DMAC
    // negates BGACK within a clock of its last AS negation, and the two
    // synchronizers plus the tick-paced FSM could otherwise drop that last
    // record (seen as one stale word in the shadow per ~10^5 DMA writes).
    reg snoop_arm = 1'b0;
    always @(posedge clk)
        if (snooping && cyc_s) snoop_arm <= 1'b1;
        else if (cyc_end)      snoop_arm <= 1'b0;

    // ---- bus slave for the PSRAM window ----
    // Runs while another master owns the bus (a granted DMAC, or the real
    // CPU in passive mode).  A read: start the PSRAM, turn the D buffer
    // around, drive the word, assert DTACK, hold until AS is negated.  A
    // write: wait for the data strobes (data valid), store, assert DTACK.
    // A cycle that ends (AS negated) before we answer is simply dropped:
    // the machine's own bus-error timer has terminated it.
    localparam SL_IDLE = 4'd0, SL_RD = 4'd1, SL_RD_FLIP = 4'd2, SL_RD_ON = 4'd3,
               SL_RD_PF = 4'd4, SL_HOLD = 4'd5, SL_REL1 = 4'd6, SL_REL2 = 4'd7, SL_WR0 = 4'd8,
               SL_RD_DT = 4'd9;   // the word is on the bus (IO register captured it at a rising edge): DTACK
    reg [3:0] sl = SL_IDLE;
    // The DTACK driver is an open-drain MOSFET on EXDTACK (1.2 k pull-up): the
    // line needs ~100 ns to rise once released, and the FSM releases only
    // after the 3-sample AS check below.  Gate the pin with the raw AS input
    // so that DTACK goes away the moment the master negates AS; a glitch on
    // AS then drops DTACK for a few ns, which the master at worst sees as a
    // missed sample (one more wait state) while the data stays driven.
    assign dtack_drv = (dtack_drv_r & ~as_n_i) | (dtack_test && own);   // self test: driver on whenever we own the bus (idle, and during our own cycles: the Pi reads an unmapped address to see whether EXDTACK reaches DTACK)
    wire sl_active = !own && ps_slave && ps_en;
    // AS asserted (synchronised) starts a cycle; the cycle is over only when
    // AS and both data strobes are negated.  A real end negates them together
    // (S7), so this adds no delay; a glitch on AS alone (seen on the 2.1 board
    // while we drive data, about 1 in 2000 slave reads) leaves a strobe
    // asserted and is ignored - the word and DTACK stay on the bus.  Waiting
    // 3 samples on AS instead delayed the release by 2 clocks and at 10 MHz
    // the DMAC's following write to the onboard RAM was lost 6% of the time.
    reg  sl_hit = 1'b0;                                    // hit(la_i) a clock late: la_i settles well before the synchronised strobes
    always @(posedge clk) sl_hit <= hit(la_i[23:16]);
    wire sl_as     = ~as_s[1];
    wire sl_end    = as_s[1] & uds_s[1] & lds_s[1];        // AS, UDS, LDS all negated (synchronised)
    wire sl_ds     = ~uds_s[1] | ~lds_s[1];
    // Read-ahead for the slave path: two 2-word buffers (pairs).  After a read
    // of word X the words X+1.. are fetched two per PSRAM frame into a free
    // pair, so a DMAC reading sequentially gets DTACK a few clocks after DS.
    // Writes are posted (DTACK as soon as the data is captured and the frame
    // started; the next access waits on ps_busy).  Any write drops the
    // buffers.  A pair never spans the chip boundary (addr[23]).
    reg        pa_v0 = 1'b0, pa_v1 = 1'b0, pb_v0 = 1'b0, pb_v1 = 1'b0;
    reg [23:1] pa_a = 23'd0, pb_a = 23'd0;
    reg [23:1] pa_a1 = 23'd0, pb_a1 = 23'd0, sp_a1 = 23'd0;   // = *_a + 1, registered (no adder in the compare paths)
    reg [15:0] pa_d0 = 16'd0, pa_d1 = 16'd0, pb_d0 = 16'd0, pb_d1 = 16'd0;
    reg        sp_out = 1'b0, sp_sel = 1'b0, sp_two = 1'b0, sp_dirty = 1'b0, sp_run = 1'b0;
    reg [23:1] sp_a = 23'd0;          // address of the fetch in flight
    reg [23:1] sp_next = 23'd0;       // next word to fetch for the stream
    wire hit_a0 = pa_v0 && (pa_a == la_i);
    wire hit_a1 = pa_v1 && (pa_a1 == la_i);
    wire hit_b0 = pb_v0 && (pb_a == la_i);
    wire hit_b1 = pb_v1 && (pb_a1 == la_i);
    wire sp_hit = hit_a0 | hit_a1 | hit_b0 | hit_b1;
    wire [15:0] sp_hit_d = hit_a0 ? pa_d0 : hit_a1 ? pa_d1 : hit_b0 ? pb_d0 : pb_d1;
    wire soon0  = sp_out && (sp_a == la_i);
    wire soon1  = sp_out && sp_two && (sp_a1 == la_i);
    wire pa_free = !pa_v0 && !pa_v1 && !(sp_out && !sp_sel);
    wire pb_free = !pb_v0 && !pb_v1 && !(sp_out && sp_sel);
    // the controller shows busy only 2 clocks after a request lands: never
    // issue in the clocks right after our own request (a request made then is
    // ignored and a read-ahead would wait for an ack that never comes)
    reg  ps_req_s_d = 1'b0;
    wire ps_free = !ps_busy && !ps_req_s && !ps_req_s_d;
    reg  [10:0] sp_wd = 11'd0;                           // read-ahead watchdog: drop a fetch that never acks
    wire sp_can  = sp_run && !sp_out && ps_free && (pa_free || pb_free) && !own && ps_en;
    wire sp_last = &sp_next[22:1];                          // last word of a chip: fetch 1
    always @(posedge clk) begin
        ps_req_s <= 1'b0; ps_two_s <= 1'b0; ps_req_s_d <= ps_req_s;
        if (sp_out) sp_wd <= sp_wd + 11'd1; else sp_wd <= 11'd0;
        if (sp_out && (&sp_wd)) begin sp_out <= 1'b0; sp_run <= 1'b0; end   // ~33 us without an ack: give up (safety, never seen in sim)
        if (ps_ack && sp_out) begin                        // a read-ahead frame finished
            sp_out <= 1'b0;
            if (!sp_sel) begin pa_a <= sp_a; pa_a1 <= sp_a1; pa_d0 <= ps_rdata; pa_d1 <= ps_rdata2; pa_v0 <= !sp_dirty; pa_v1 <= !sp_dirty && sp_two; end
            else         begin pb_a <= sp_a; pb_a1 <= sp_a1; pb_d0 <= ps_rdata; pb_d1 <= ps_rdata2; pb_v0 <= !sp_dirty; pb_v1 <= !sp_dirty && sp_two; end
        end
        // a write drops only the buffered words it overlaps (a DMAC copying
        // PSRAM to PSRAM alternates reads and writes: the stream must survive)
        if (ps_req && ps_we) begin
            if (ps_addr[23:1] == pa_a || ps_addr[23:1] == pa_a1) begin pa_v0 <= 1'b0; pa_v1 <= 1'b0; end
            if (ps_addr[23:1] == pb_a || ps_addr[23:1] == pb_a1) begin pb_v0 <= 1'b0; pb_v1 <= 1'b0; end
            if (sp_out && (ps_addr[23:1] == sp_a || ps_addr[23:1] == sp_a1)) sp_dirty <= 1'b1;
        end
        if (!ps_en) begin pa_v0 <= 1'b0; pa_v1 <= 1'b0; pb_v0 <= 1'b0; pb_v1 <= 1'b0; sp_run <= 1'b0; end
        case (sl)
        SL_IDLE: begin
            dtack_drv_r <= 1'b0;
            // Decide only once a data strobe is on: R/W reaches its synchronizer
            // a clock after AS at a back-to-back DMAC cycle boundary and a write
            // seen as a read (bus driven, DTACK, nothing stored) lost 1 word in 10
            // of a burst on the real machine.  A read has DS with AS; a write has
            // DS a bus clock later, by which time R/W (and the data) are stable.
            if (sl_active && sl_as && sl_ds && sl_hit) begin
                if (rw_s[1]) begin                         // read
                    if (sp_hit) begin                      // buffered: answer at once
                        sl_ld <= sp_hit_d;
                        if (hit_a0) pa_v0 <= 1'b0;
                        if (hit_a1) begin pa_v0 <= 1'b0; pa_v1 <= 1'b0; end
                        if (hit_b0) pb_v0 <= 1'b0;
                        if (hit_b1) begin pb_v0 <= 1'b0; pb_v1 <= 1'b0; end
                        sl_oe_n <= 1'b1;
                        sl <= SL_RD_FLIP;
                    end else if (soon0 || soon1) begin     // its frame is still running
                        sl <= SL_RD_PF;
                    end else if (ps_free) begin            // stream (re)start: fetch the word itself
                        ps_req_s  <= 1'b1; ps_we_s <= 1'b0;
                        ps_addr_s <= {la_i, 1'b0}; ps_be_s <= 2'b11;
                        pa_v0 <= 1'b0; pa_v1 <= 1'b0; pb_v0 <= 1'b0; pb_v1 <= 1'b0;
                        sp_next <= la_i + 23'd1; sp_run <= 1'b1;
                        sl <= SL_RD;
                    end
                end else                                   // write: the other strobe may be a clock behind
                    sl <= SL_WR0;                          // in its synchronizer: sample both next clock
            end else if (sp_can && !passive) begin
                ps_req_s <= 1'b1; ps_we_s <= 1'b0; ps_two_s <= !sp_last; ps_addr_s <= {sp_next, 1'b0}; ps_be_s <= 2'b11;
                sp_out <= 1'b1; sp_sel <= !pa_free; sp_a <= sp_next; sp_a1 <= sp_next + 23'd1; sp_two <= !sp_last; sp_dirty <= 1'b0;
                sp_next <= sp_next + (sp_last ? 23'd1 : 23'd2);
            end
        end
        SL_WR0: begin                                      // data strobes settled, data valid
            if (sl_end) sl <= SL_IDLE;
            else if (ps_free) begin                        // (a read-ahead frame may still be running)
                ps_req_s   <= 1'b1; ps_we_s <= 1'b1;
                ps_addr_s  <= {la_i, 1'b0};
                ps_wdata_s <= ld_i;
                ps_be_s    <= {~uds_s[1], ~lds_s[1]};
                dtack_drv_r <= 1'b1;                       // posted: the frame completes on its own
                sl <= SL_HOLD;
            end
        end
        SL_RD: begin
            if (sl_end) begin sl <= SL_IDLE; dbg_gone <= dbg_gone + 4'd1; end   // cycle gone (bus error timer)
            else if (ps_ack) begin
                sl_ld   <= ps_rdata;
                sl_oe_n <= 1'b1;                           // buffer off before flipping
                sl <= SL_RD_FLIP;
            end
        end
        SL_RD_PF: begin                                    // waiting for the read-ahead holding this word
            if (sl_end) begin sl <= SL_IDLE; dbg_gone <= dbg_gone + 4'd1; end
            else if (ps_ack && sp_dirty) sl <= SL_IDLE;    // overwritten while in flight: read it for real
            else if (ps_ack) begin
                sl_ld <= (sp_a == la_i) ? ps_rdata : ps_rdata2;   // (sp_a1 == la_i otherwise)
                // the pair being filled: drop what was consumed (the fill above lands this clock too)
                if (!sp_sel) begin pa_v0 <= 1'b0; if (sp_a1 == la_i) pa_v1 <= 1'b0; end
                else         begin pb_v0 <= 1'b0; if (sp_a1 == la_i) pb_v1 <= 1'b0; end
                sl_oe_n <= 1'b1;
                sl <= SL_RD_FLIP;
            end
        end
        SL_RD_FLIP: begin
            sl_dir   <= 1'b1;
            sl_drive <= 1'b1;
            sl <= SL_RD_ON;
        end
        SL_RD_ON: begin
            sl_oe_n <= 1'b0;                               // buffer on; the data output register (bus-clock
            sl <= SL_RD_DT;                                // synchronous, vmpu68_top) shows sl_ld from its next rising edge
        end
        SL_RD_DT: begin
            // sl_ld has been stable for >= 3 clk here, so the first tick16 (a
            // rising edge detected at least a clk after sl_ld settled) means the
            // output register holds it and the word is on the bus: DTACK now.
            if (sl_end) begin                              // cycle gone (bus error timer)
                sl_oe_n <= 1'b1;
                sl <= SL_REL1;
                dbg_gone <= dbg_gone + 4'd1;
            end else if (tick16) begin
                dtack_drv_r <= 1'b1;
                sl <= SL_HOLD;
            end
        end
        SL_HOLD: begin                                     // until the master ends the cycle
            if (sp_can) begin                              // keep the stream ahead while the master finishes
                ps_req_s <= 1'b1; ps_we_s <= 1'b0; ps_two_s <= !sp_last; ps_addr_s <= {sp_next, 1'b0}; ps_be_s <= 2'b11;
                sp_out <= 1'b1; sp_sel <= !pa_free; sp_a <= sp_next; sp_a1 <= sp_next + 23'd1; sp_two <= !sp_last; sp_dirty <= 1'b0;
                sp_next <= sp_next + (sp_last ? 23'd1 : 23'd2);
            end
            if (sl_end) begin
                dtack_drv_r <= 1'b0;
                sl_oe_n <= 1'b1;
                sl <= SL_REL1;
            end
        end
        SL_REL1: begin
            sl_drive <= 1'b0;
            sl_dir   <= 1'b0;
            sl <= SL_REL2;
        end
        SL_REL2: begin
            sl_oe_n <= 1'b0;                               // back to input (snoop)
            sl <= SL_IDLE;
        end
        default: sl <= SL_IDLE;
        endcase
        // ---- slave-path debug (page 1: live state, 2: AS-in-window / starts, 3: DTACKs / BERRs during our cycle) ----
        // ---- slave-path counters ----
        dbg_dt_prev <= dtack_drv_r;
        if (dbg_clr) begin
            dbg_gone <= 4'd0; dbg_as1 <= 4'd0; dbg_dt8 <= 8'd0;
        end else begin
            if (own) as_hi_cnt <= 3'd0;
            else if (as_s[1]) begin if (as_hi_cnt != 3'd7) as_hi_cnt <= as_hi_cnt + 3'd1; end
            else begin
                as_hi_cnt <= 3'd0;
                if (as_hi_cnt == 3'd1 || as_hi_cnt == 3'd2) dbg_as1 <= dbg_as1 + 4'd1;
            end
            if (dtack_drv_r && !dbg_dt_prev) dbg_dt8 <= dbg_dt8 + 8'd1;
        end
        case (dbg_sel)
        3'd1: dbg_byte <= dbg_dt8;                       // DTACKs given (mod 256)
        3'd2: dbg_byte <= {dbg_as1, dbg_gone};           // AS glitches (1-2 clocks) / cycles that ended before our DTACK (mod 16)
        default: dbg_byte <= 8'h00;
        endcase
        if (own && sl != SL_IDLE) begin                    // we took the bus back: reset the slave path
            sl <= SL_IDLE; dtack_drv_r <= 1'b0; sl_oe_n <= 1'b0; sl_drive <= 1'b0; sl_dir <= 1'b0;
        end
    end


    // next-state helpers for the prefetch stream (END dispatches with the post-push values)
    wire [3:0]  pf_cnt_n = pf_cnt + 4'd1;
    wire        pf_run_n = !p_bad && !(&la_o[15:1]) && (p_pf || pf_run);
    wire [23:1] pf_a_n   = la_o + 23'd1;
    reg         snoop_afull_r = 1'b0;    // a clock late (the FIFO keeps 768 words of margin): off the grant path's critical cone
    reg         c_hit = 1'b0;            // hit(c_addr) a clock late; cmd_settle blanks the command branches while the head changes
    reg  [1:0]  cmd_settle = 2'd0;
    reg         cmd_rdy_d = 1'b0;
    wire        cmd_fresh = cmd_rdy && !cmd_rdy_d;   // the head arrived this clock: c_hit is not yet for it
    wire        grant_ok = br_s && !snoop_afull_r && (!cmd_rdy || c_abr);
    wire        next_is_write = cmd_rdy && !c_rw && (c_fc != 3'b111) && !grant_ok;

    // tick16h dispatch: used by IDLE and by the tail of END (so a 0-wait read
    // is 4 bus clocks AS-to-AS although the address leads AS by a clock).
    // commands posted before BR land first; then the grant (throttled while
    // the snoop FIFO drains); then the commands posted while the request was
    // pending (see the FIFO).  Speculative fetches come last.
    task dispatch;
        input        from_end;     // END: the strobes are still on the bus - a grant waits for IDLE
        input        s_run;        // stream state to use (END passes its updated values)
        input [23:1] s_a;
        input [3:0]  s_cnt;
        input [2:0]  s_fc;
    begin
        if (passive) begin
            pf_run <= 1'b0;          // hand the bus to the real CPU (same turnaround as a grant)
            pf_wp  <= 4'd0; pf_rp <= 4'd0;
            if (from_end || rel_busy)
                st <= ST_IDLE;
            else begin
                a_oe_n <= 1'b1;
                d_oe_n <= 1'b1;
                own    <= 1'b0;
                st <= ST_GISO;
            end
        end else if (grant_ok) begin
            pf_run <= 1'b0;          // another master: stop fetching (keep the words)
            if (from_end || rel_busy)
                st <= ST_IDLE;
            else begin
                bg_n   <= 1'b0;
                a_oe_n <= 1'b1;      // isolate before turnaround (A and D buffers)
                d_oe_n <= 1'b1;
                own    <= 1'b0;
                wdog   <= 12'd0;
                st <= ST_GISO;
            end
        end else if (cmd_settle != 2'd0 || cmd_fresh) begin
            st <= ST_IDLE;           // the head just changed or arrived: its registered decode settles first
        end else if (cmd_rdy && !c_rw && c_fc == 3'b111) begin   // CPU-space write: engine configuration, no bus cycle
            if (c_addr[3:1] == 3'd1) begin cfg_rd5 <= c_wdata[0]; cfg_valid <= 1'b1; end
            cmd_pop <= 1'b1;
            st <= ST_IDLE;
        end else if (cmd_rdy && c_hit) begin
            // the Pi's command lands in the PSRAM window: serve it internally (no bus cycle)
            if (!ps_busy) begin
                la_o    <= c_addr;   // (pf bookkeeping in ST_PS uses la_o/fc_o like ST_END)
                fc_o    <= c_fc;
                rw_o    <= 1'b1;
                p_a0    <= c_a0;
                p_rw    <= c_rw;
                p_word  <= c_word;
                p_pf    <= c_pf && c_rw;
                p_spec  <= 1'b0;
                p_bad   <= 1'b0;
                ps_req_m   <= 1'b1;
                ps_we_m    <= !c_rw;
                ps_addr_m  <= {c_addr, 1'b0};      // even address; the controller selects the byte from ps_be
                ps_wdata_m <= c_word ? c_wdata : {c_wdata[7:0], c_wdata[7:0]};
                ps_be_m    <= c_word ? 2'b11 : (c_a0 ? 2'b01 : 2'b10);
                // a streamed read (the FIFO is empty: room for 8) fetches to the end of the 32-byte block
                ps_len_m   <= (c_pf && c_rw && c_word) ? pf_len_c : 5'd1;
                ps_nw      <= 4'd0;
                wb_addr    <= c_addr; wb_init <= 1'b1;
                wb_st      <= 3'd0;
                cmd_pop <= 1'b1;
                vpa_flag <= 1'b0;
                pf_run <= 1'b0;
                pf_wp  <= 4'd0;
                pf_rp  <= 4'd0;
                st <= ST_PS; ps_wd <= 12'd0;
            end else
                st <= ST_IDLE;       // PSRAM frame still running (a slave access just ended): wait
        end else if (cmd_rdy) begin
            la_o    <= c_addr;
            fc_o    <= c_fc;
            rw_o    <= c_rw;
            p_a0    <= c_a0;
            p_wdata <= c_wdata;
            p_rw    <= c_rw;
            p_word  <= c_word;
            p_pf    <= c_pf && c_rw;
            p_spec  <= 1'b0;
            p_bad   <= 1'b0;
            cmd_pop <= 1'b1;
            vpa_flag <= 1'b0;
            wdog <= 12'd0;
            pf_run <= 1'b0;          // any command flushes the prefetch stream
            pf_wp  <= 4'd0;
            pf_rp  <= 4'd0;
            if (c_rw)
                st <= rd5 ? ST_RDW : ST_ADDR;
            else begin
                ld_o_m <= c_word ? c_wdata : {c_wdata[7:0], c_wdata[7:0]};
                st <= ST_WSETUP;
            end
        end else if (br_s) begin
            pf_run <= 1'b0;          // request pending, snoop FIFO full: wait
            rw_o <= 1'b1;
            st <= ST_IDLE;
        end else if (s_run && s_cnt <= 4'd4 && hit(s_a[23:16])) begin
            if (!ps_busy) begin      // speculative words from the PSRAM: a burst once 4 words of room are free
                la_o    <= s_a;
                fc_o    <= s_fc;
                rw_o    <= 1'b1;
                p_a0    <= 1'b0;
                p_rw    <= 1'b1;
                p_word  <= 1'b1;
                p_pf    <= 1'b0;
                p_spec  <= 1'b1;
                p_bad   <= 1'b0;
                ps_req_m  <= 1'b1;
                ps_we_m   <= 1'b0;
                ps_addr_m <= {s_a, 1'b0};
                ps_be_m   <= 2'b11;
                ps_len_m  <= spec_len;   // (only dispatched from IDLE: a bus stream never runs into the window inside a 64 KB block)
                ps_nw     <= 4'd0;
                wb_st     <= 3'd0;
                st <= ST_PS; ps_wd <= 12'd0;
            end else begin
                rw_o <= 1'b1;
                st <= ST_IDLE;
            end
        end else if (s_run && s_cnt != 4'd8 && !hit(s_a[23:16])) begin
            la_o    <= s_a;          // speculative word read on the bus (outside the window), same FC as the command
            fc_o    <= s_fc;
            rw_o    <= 1'b1;
            p_a0    <= 1'b0;
            p_rw    <= 1'b1;
            p_word  <= 1'b1;
            p_pf    <= 1'b0;
            p_spec  <= 1'b1;
            p_bad   <= 1'b0;
            wdog <= 12'd0;
            st <= rd5 ? ST_RDW : ST_ADDR;
        end else begin
            rw_o <= 1'b1;            // idle: R/W high like a 68000 between cycles (FPGA 1.0.1 did the same)
            st <= ST_IDLE;
        end
    end
    endtask

    always @(posedge clk) begin
        cmd_pop <= 1'b0;
        snoop_push <= 1'b0;
        ps_wnext_m <= 1'b0;
        snoop_afull_r <= snoop_afull;
        c_hit <= hit(c_addr[23:16]);
        cmd_rdy_d <= cmd_rdy;
        if (cmd_pop) cmd_settle <= 2'd3; else if (cmd_settle != 2'd0) cmd_settle <= cmd_settle - 2'd1;
        cont_ok <= cmd_rdy && !c_rw && c_word && (c_fc == fc_o) && (c_addr == wb_next) && (wb_next[4:1] != 4'd0);   // the next word of the open frame, inside its 32-byte block
        ps_req_m <= 1'b0;

        if (flags_clr) begin
            berr_flag <= 1'b0;
            timeout_flag <= 1'b0;
        end

        // a real 68000-style write cycle spans >= 4 bus clocks (>= 11 samples);
        // shorter pulses are the bus floating around DMAC grant/release
        if (snoop_arm && cyc_end && snoop_wr && cyc_n == 2'd3) begin
            // continuation flag [47]; diagnostics in the spare bits: R/W at
            // the last in-cycle sample [46], FC [20:18], sample count-1 [17:16]
            snoop_din  <= {snoop_cont, rw_s[2], snoop_hold[45:18], cyc_n, snoop_hold[15:0]};
            snoop_push <= 1'b1;
        end

        // prefetch FIFO pop (end of a DATA read strobe); a flush below wins
        if (pf_pop && pf_cnt != 4'd0)
            pf_rp <= pf_rp + 4'd1;

        // the strobe registers follow each other between decisions (DDR output):
        // after a rising-edge value was decided (tick16h) the falling-edge
        // register copies it at the next tick16, and vice versa
        if (tick16)  begin as_n_f <= as_n_r; uds_n_f <= uds_n_r; lds_n_f <= lds_n_r; end
        if (tick16h) begin as_n_r <= as_n_f; uds_n_r <= uds_n_f; lds_n_r <= lds_n_f; end

        // data-buffer release after a write (see rel_req)
        if (rel_req && tick16h) begin
            rel_req <= 1'b0; d_oe_n <= 1'b1; rel <= 2'd2;
        end else if (rel == 2'd2) begin
            ld_drive_m <= 1'b0; d_dir <= 1'b0; rel <= 2'd1;
        end else if (rel == 2'd1) begin
            d_oe_n <= 1'b0; rel <= 2'd0;
        end

        if (adv) case (st)
        ST_IDLE: begin                   // (tick16h) address/data decisions (captured at the rising edge)
            own  <= 1'b1;
            bg_n <= 1'b1;
            vma_req <= 1'b0;
            a_oe_n <= 1'b0;
            dispatch(1'b0, pf_run, pf_a, pf_cnt, pf_fc);
        end

        ST_WSETUP: begin                 // (tick16) the previous cycle's strobes left the bus at the falling edge just before
            if (rel_busy) begin end      // its data release is still running (rare): next tick
            else if (d_dir) begin        // the D buffer already drives (write after write)
                pre_cnt <= wr_setup;
                st <= (wr_setup != 2'd0) ? ST_RDW : ST_ADDR;
            end else begin               // bus -> FPGA so far: turn it around at clk rate
                d_oe_n <= 1'b1;
                st <= ST_WEN;
            end
        end

        ST_WEN: begin                    // (clk) buffer is off: flip, FPGA drives its pins
            d_dir    <= 1'b1;
            ld_drive_m <= 1'b1;
            st <= ST_WEN2;
        end

        ST_WEN2: st <= ST_WEN3;          // (clk) the previous cycle's device has let go of the bus by now

        ST_WEN3: begin                   // (clk) data flows to the bus
            d_oe_n <= 1'b0;
            pre_cnt <= wr_setup;
            st <= (wr_setup != 2'd0) ? ST_RDW : ST_ADDR;
        end

        ST_RDW: begin                    // (tick16h) idle tick(s) before AS: rd5 for reads, wr_setup for writes
            if (p_rw || pre_cnt <= 2'd1) st <= ST_ADDR;
            else pre_cnt <= pre_cnt - 2'd1;
        end

        ST_ADDR: begin                   // (tick16h) AS (+ DS for a read) asserted at the next rising edge
            as_n_r <= 1'b0;
            if (p_rw) begin
                uds_n_r <= !(p_word || !p_a0);
                lds_n_r <= !(p_word ||  p_a0);
                st <= ST_WAIT;
            end else
                st <= ST_STROBE;         // write: DS a clock later (68000 S4)
        end

        ST_STROBE: begin                 // (tick16h, write) DS asserted at the next rising edge
            uds_n_r <= !(p_word || !p_a0);
            lds_n_r <= !(p_word ||  p_a0);
            st <= ST_WAIT;
        end

        ST_WAIT: begin                   // (tick16) strobes released at the next falling edge once the cycle ends
            wdog <= wdog + 12'd1;
            if (dtack_s) begin
                as_n_f <= 1'b1; uds_n_f <= 1'b1; lds_n_f <= 1'b1;
                st <= ST_END;
            end else if (berr_s) begin
                if (!p_spec) berr_flag <= 1'b1;   // a speculative fault is not the Pi's
                p_bad <= 1'b1;
                as_n_f <= 1'b1; uds_n_f <= 1'b1; lds_n_f <= 1'b1;
                st <= ST_END;
            end else if (vpa_s) begin
                if (p_pf || p_spec) begin // no E-cycle for a streamed read: just end it
                    p_bad <= 1'b1;       // (the Pi never streams from the I/O area)
                    as_n_f <= 1'b1; uds_n_f <= 1'b1; lds_n_f <= 1'b1;
                    st <= ST_END;
                end else begin
                    vma_req <= 1'b1;
                    st <= ST_VPA;
                end
            end else if (&wdog) begin
                if (!p_spec) timeout_flag <= 1'b1;
                p_bad <= 1'b1;
                as_n_f <= 1'b1; uds_n_f <= 1'b1; lds_n_f <= 1'b1;
                st <= ST_END;
            end
        end

        ST_VPA: begin                    // (tick16) 6800 cycle: strobes held until the E-clock engine is done
            if (!vma_done && p_rw)
                rdata <= p_word ? ld_i : (p_a0 ? {8'h00, ld_i[7:0]} : {8'h00, ld_i[15:8]});
            if (vma_done) begin
                vma_req <= 1'b0;
                vpa_flag <= 1'b1;
                as_n_f <= 1'b1; uds_n_f <= 1'b1; lds_n_f <= 1'b1;
                st <= ST_END;
            end
        end

        ST_END: begin                    // (tick16h) read data latched (the bus just before the strobes go up), next cycle dispatched
            if (p_pf || p_spec) begin    // streamed read: data goes to the FIFO
                if (!p_bad) begin
                    pf_q[pf_wp[2:0]] <= ld_q1;
                    pf_wp <= pf_wp + 4'd1;
                end
                // keep streaming until a fault or the end of the 64KB block
                pf_run <= pf_run_n;
                pf_a   <= pf_a_n;
                if (p_pf) pf_fc <= fc_o;
            end else if (p_rw && !vpa_flag)   // VPA cycles latched their data in ST_VPA
                rdata <= p_word ? ld_q1 : (p_a0 ? {8'h00, ld_q1[7:0]} : {8'h00, ld_q1[15:8]});
            // a write's data stays driven until the next tick16h unless the next
            // command is a write taken now, whose data simply replaces it
            if (!p_rw && !next_is_write) rel_req <= 1'b1;
            dispatch(1'b1,
                     (p_pf || p_spec) ? pf_run_n : pf_run,
                     (p_pf || p_spec) ? pf_a_n : pf_a,
                     ((p_pf || p_spec) && !p_bad) ? pf_cnt_n : pf_cnt,
                     p_pf ? fc_o : pf_fc);
        end

        ST_PS: begin                     // (clk) PSRAM access; no bus activity
            ps_wd <= ps_wd + 12'd1;
            if (wb_init) begin wb_next <= wb_addr + 23'd1; wb_init <= 1'b0; end   // (the frame takes several clocks to open: ready in time)
            // streamed read: every word of the burst goes to the FIFO as it arrives
            if (ps_rvalid && (p_pf || p_spec)) begin
                pf_q[pf_wp[2:0]] <= ps_rword;
                pf_wp <= pf_wp + 4'd1;
                ps_nw <= ps_nw + 4'd1;                 // words of the burst received (= its length at ack)
            end
            // word write: continue the frame with the next command when it is the
            // next word of the same 32-byte block (popped once the controller took it)
            case (wb_st)
            3'd1: wb_st <= 3'd3;                         // offered: the controller sees it this clock, answers the next
            3'd3: begin
                if (ps_wtaken) begin cmd_pop <= 1'b1; wb_addr <= wb_next; wb_next <= wb_next + 23'd1; wb_st <= 3'd2; end   // taken: pop it
                else wb_st <= 3'd0;                      // refused (the frame is closing): it stays queued for a new frame
            end
            3'd2: wb_st <= 3'd4;                         // the FIFO advances, its RAM output follows, cont_ok follows that
            3'd4: wb_st <= 3'd5;
            3'd5: wb_st <= 3'd0;
            default:
                if (!p_rw && p_word && ps_wmore && cont_ok && !wb_init) begin
                    ps_wdata_m <= c_wdata;
                    ps_wnext_m <= 1'b1;
                    wb_st      <= 3'd1;
                end
            endcase
            if (&ps_wd) begin            // no ack in ~64 us: the request was lost - fail the command, do not hang the Pi
                timeout_flag <= 1'b1;
                pf_run <= 1'b0;
                st <= passive ? ST_PASSIVE : ST_IDLE;
            end else if (ps_ack) begin
                if (p_pf || p_spec) begin
                    // the burst (ps_nw words from la_o, inside one 32-byte block) ends the
                    // 64 KB block when it started in its last 32 bytes and reached word 15
                    pf_run <= !((&la_o[15:5]) && (({1'b0, la_o[4:1]} + {1'b0, ps_nw}) == 5'd16)) && (p_pf || pf_run);
                    pf_a   <= la_o + {19'd0, ps_nw};
                    if (p_pf) pf_fc <= fc_o;
                end else if (p_rw)
                    rdata <= p_word ? ps_rdata : (p_a0 ? {8'h00, ps_rdata[7:0]} : {8'h00, ps_rdata[15:8]});
                st <= passive ? ST_PASSIVE : ST_IDLE;
            end
        end

        ST_PASSIVE: begin                // (clk) a real CPU runs; we snoop and (slave path) serve the window
            own  <= 1'b0;
            bg_n <= 1'b1;
            if (!passive) begin
                a_oe_n <= 1'b1;
                st <= ST_UNGISO;
            end else if (cmd_rdy && !c_rw && c_fc == 3'b111) begin   // configuration write: consumed as usual
                if (c_addr[3:1] == 3'd1) begin cfg_rd5 <= c_wdata[0]; cfg_valid <= 1'b1; end
                cmd_pop <= 1'b1;
            end else if (cmd_rdy && c_hit && cmd_settle == 2'd0 && !cmd_fresh && !ps_busy && sl == SL_IDLE) begin
                p_a0 <= c_a0; p_rw <= c_rw; p_word <= c_word; p_pf <= 1'b0; p_spec <= 1'b0; p_bad <= 1'b0;
                ps_req_m   <= 1'b1;
                ps_we_m    <= !c_rw;
                ps_addr_m  <= {c_addr, 1'b0};      // even address; the controller selects the byte from ps_be
                ps_wdata_m <= c_word ? c_wdata : {c_wdata[7:0], c_wdata[7:0]};
                ps_be_m    <= c_word ? 2'b11 : (c_a0 ? 2'b01 : 2'b10);
                ps_len_m   <= 5'd1; ps_nw <= 4'd0; wb_addr <= c_addr; wb_init <= 1'b1; wb_st <= 3'd0;
                cmd_pop  <= 1'b1;
                st <= ST_PS; ps_wd <= 12'd0;
            end else if (cmd_rdy && !c_hit && cmd_settle == 2'd0 && !cmd_fresh) begin
                cmd_pop <= 1'b1;         // no bus for the Pi in this mode: fail the command
                timeout_flag <= 1'b1;
                if (c_rw) rdata <= 16'hFFFF;
            end
        end

        // ---- bus grant + snoop ----
        ST_GISO: begin                       // pins are Z, buffers are off
            a_dir    <= 1'b0;                // turn around toward snoop
            d_dir    <= 1'b0;
            ld_drive_m <= 1'b0;
            if (passive) begin
                a_oe_n <= 1'b0;              // buffer on, input: watch the real CPU
                d_oe_n <= 1'b0;
                st <= ST_PASSIVE;
            end else
                st <= ST_GRANT;
        end

        ST_GRANT: begin                      // BG# asserted, wait BGACK#
            a_oe_n <= 1'b0;                  // buffers on, snooping
            d_oe_n <= 1'b0;
            // BGACK assertion and BR release arrive near-simultaneously from
            // a real DMAC; their separate synchronizers can skew by a clock.
            // Only treat BR-release as a withdrawal after a grace period,
            // and always give BGACK priority.
            if (bgack_s) begin
                bg_n <= 1'b1;
                st <= ST_GRUN;
            end else if (!br_s) begin
                wdog <= wdog + 12'd1;
                if (wdog >= 12'd4) begin
                    bg_n <= 1'b1;
                    a_oe_n <= 1'b1;
                    st <= ST_UNGISO;
                end
            end else
                wdog <= 12'd0;
        end

        ST_GRUN: begin                       // alternate master owns the bus (snooping)
            // keep the A buffer (address + strobes) on until the last cycle's
            // AS is seen negated, so its record is captured from real pins
            if (!bgack_s && as_s[1]) begin
                a_oe_n <= 1'b1;
                st <= ST_UNGISO;
            end
        end

        ST_UNGISO: begin                     // buffer off: flip back and drive
            a_dir <= 1'b1;
            own   <= 1'b1;
            st <= ST_IDLE;
        end

        default: st <= ST_IDLE;
        endcase
    end

endmodule
