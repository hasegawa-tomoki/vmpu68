// Standalone test of psram_qpi against the behavioral PSRAM model.
`timescale 1ns/1ps
`default_nettype none

module tb_psram;
    reg clk = 0;
    always #8 clk = ~clk;              // 62.5 MHz

    reg        req = 0, we = 0, two = 0, wnext = 0;
    reg [4:0]  len = 0;
    reg [23:0] addr = 0;
    reg [15:0] wdata = 0;
    reg [1:0]  be = 2'b11;
    wire [15:0] rdata, rdata2, rword;
    wire ack, busy, ready, present, rvalid, wmore, wtaken;
    wire [2:0] fst_o;
    wire [1:0] ce_n;
    wire sclk;
    wire [3:0] sio_o;
    wire sio_oe;
    wire [3:0] sio;
    assign sio = sio_oe ? sio_o : 4'bzzzz;

    psram_qpi #(.DIV(2), .WAIT_EB(6), .INIT_WAIT(300)) dut (
        .clk(clk), .req(req), .we(we), .two(two), .len(len), .addr(addr), .wdata(wdata), .be(be),
        .wnext(wnext), .wmore(wmore), .wtaken(wtaken),
        .rdata(rdata), .rdata2(rdata2), .rvalid(rvalid), .rword(rword), .ack(ack), .busy(busy), .ready(ready), .present(present), .fst_o(fst_o),
        .ce_n(ce_n), .sclk(sclk), .sio_o(sio_o), .sio_oe(sio_oe), .sio_i(sio)
    );
    psram_model #(.AW(16), .NAME("chip0")) m0 (.ce_n(ce_n[0]), .sclk(sclk), .sio(sio));
    psram_model #(.AW(16), .NAME("chip1")) m1 (.ce_n(ce_n[1]), .sclk(sclk), .sio(sio));

    integer errors = 0;
    task xfer(input w, input [23:0] a, input [15:0] d, input [1:0] b, output [15:0] out);
        begin
            @(posedge clk); while (busy) @(posedge clk);
            #1 we = w; addr = a; wdata = d; be = b; req = 1; len = 1; two = 0;
            @(posedge clk); #1 req = 0;
            @(posedge ack); out = rdata;
            @(posedge clk);
        end
    endtask
    task check(input [63:0] name, input [15:0] got, input [15:0] exp);
        if (got !== exp) begin $display("FAIL %0s: got %04x expected %04x", name, got, exp); errors = errors + 1; end
        else $display("pass %0s: %04x", name, got);
    endtask

    // burst read: len words from a, collected from rvalid/rword
    reg [15:0] got [0:15];
    integer    ngot;
    always @(posedge clk) if (rvalid) begin got[ngot] <= rword; ngot <= ngot + 1; end
    task burst_read(input [23:0] a, input [4:0] n);
        begin
            @(posedge clk); while (busy) @(posedge clk);
            ngot = 0;
            #1 we = 0; addr = a; len = n; two = 0; req = 1;
            @(posedge clk); #1 req = 0;
            @(posedge ack); @(posedge clk);
        end
    endtask
    // open-frame write: the first word by req, the others offered on wmore
    integer wi;
    task burst_write(input [23:0] a, input [4:0] n, input [15:0] d0);
        begin
            @(posedge clk); while (busy) @(posedge clk);
            #1 we = 1; addr = a; wdata = d0; be = 2'b11; len = 1; two = 0; req = 1;
            @(posedge clk); #1 req = 0;
            wi = 1;
            while (wi < n) begin
                @(posedge clk);
                if (wmore) begin
                    #1 wdata = d0 + wi; wnext = 1;
                    @(posedge clk); #1 wnext = 0;
                    @(posedge clk);
                    if (!wtaken) begin $display("FAIL burst_write: word %0d not taken", wi); errors = errors + 1; wi = n; end
                    else wi = wi + 1;
                end
                if (ack) begin $display("FAIL burst_write: frame closed after %0d words", wi); errors = errors + 1; wi = n; end
            end
            @(posedge ack); @(posedge clk);
        end
    endtask

    reg [15:0] r;
    integer i;
    time t0;
    initial begin #600000 $display("TIMEOUT ist=%0d fst=%0d ready=%b", dut.ist, dut.fst, ready); $finish; end
    initial begin
        $dumpfile("/tmp/tb_psram.vcd"); $dumpvars(1, tb_psram); $dumpvars(1, dut);
        wait (ready);
        $display("ready @%0t present=%b (chip0 A55A at 0: %02x%02x, chip1 5AA5 at 0: %02x%02x)", $time, present,
                 m0.mem[0], m0.mem[1], m1.mem[0], m1.mem[1]);
        if (!present) begin $display("FAIL self test"); errors = errors + 1; end

        xfer(1, 24'h000100, 16'h1234, 2'b11, r);
        xfer(0, 24'h000100, 16'h0000, 2'b11, r); check("word", r, 16'h1234);
        xfer(1, 24'h000102, 16'hBEEF, 2'b11, r);
        xfer(0, 24'h000102, 16'h0000, 2'b11, r); check("word2", r, 16'hBEEF);
        xfer(1, 24'h000100, 16'hAB00, 2'b10, r);           // upper byte only
        xfer(0, 24'h000100, 16'h0000, 2'b11, r); check("byte hi", r, 16'hAB34);
        xfer(1, 24'h000100, 16'h00CD, 2'b01, r);           // lower byte only
        xfer(0, 24'h000100, 16'h0000, 2'b11, r); check("byte lo", r, 16'hABCD);
        xfer(1, 24'h80FFFE, 16'h5678, 2'b11, r);           // chip 1, top of the mirrored window
        xfer(0, 24'h80FFFE, 16'h0000, 2'b11, r); check("chip1", r, 16'h5678);
        xfer(0, 24'h000102, 16'h0000, 2'b11, r); check("chip0 still", r, 16'hBEEF);

        // two-word read (the slave path's pair): rdata = first, rdata2 = second
        @(posedge clk); while (busy) @(posedge clk);
        #1 we = 0; addr = 24'h000100; two = 1; len = 0; req = 1; @(posedge clk); #1 req = 0; @(posedge ack); @(posedge clk);
        check("pair[0]", rdata, 16'hABCD); check("pair[1]", rdata2, 16'hBEEF); two = 0;

        // burst read of 8 words written one by one
        for (i = 0; i < 8; i = i + 1) xfer(1, 24'h000200 + 2 * i, 16'h1000 + i * 16'h0111, 2'b11, r);
        t0 = $time; burst_read(24'h000200, 5'd8); $display("burst read 8: %0d ns, %0d words", $time - t0, ngot);
        if (ngot != 8) begin $display("FAIL burst read count %0d", ngot); errors = errors + 1; end
        for (i = 0; i < 8; i = i + 1) check("burst", got[i], 16'h1000 + i * 16'h0111);
        burst_read(24'h000200, 5'd16); $display("burst read 16: %0d words", ngot);
        for (i = 0; i < 8; i = i + 1) check("burst16", got[i], 16'h1000 + i * 16'h0111);

        // open-frame write of 12 words, read back one by one and as a burst
        t0 = $time; burst_write(24'h000300, 5'd12, 16'h7000); $display("burst write 12: %0d ns", $time - t0);
        for (i = 0; i < 12; i = i + 1) begin xfer(0, 24'h000300 + 2 * i, 16'h0, 2'b11, r); check("wburst", r, 16'h7000 + i); end
        burst_read(24'h000300, 5'd12);
        for (i = 0; i < 12; i = i + 1) check("wburst rd", got[i], 16'h7000 + i);
        xfer(0, 24'h000318, 16'h0, 2'b11, r); check("after burst untouched", r, m0.mem[16'h318] * 256 + m0.mem[16'h319]);

        // a frame that gets no further word closes by itself
        @(posedge clk); while (busy) @(posedge clk);
        #1 we = 1; addr = 24'h000400; wdata = 16'h4444; be = 2'b11; req = 1; @(posedge clk); #1 req = 0;
        t0 = $time; @(posedge ack); $display("single write frame closed after %0d ns", $time - t0);
        xfer(0, 24'h000400, 16'h0, 2'b11, r); check("single", r, 16'h4444);
        xfer(0, 24'h000402, 16'h0, 2'b11, r); check("single next untouched", r, m0.mem[16'h402] * 256 + m0.mem[16'h403]);

        // timing of one read
        @(posedge clk); while (busy) @(posedge clk);
        t0 = $time; #1 we = 0; addr = 24'h000100; len = 1; req = 1; @(posedge clk); #1 req = 0; @(posedge ack);
        $display("read frame: %0d ns", $time - t0);

        if (errors == 0) $display("ALL TESTS PASSED"); else $display("%0d FAILURES", errors);
        $finish;
    end
endmodule
