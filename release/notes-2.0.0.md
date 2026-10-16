VMPU68 2.0.0 — PSRAM拡張メモリ対応 (Raspberry Pi 4 カーネル 2.0.0 / FPGA 2.0.0)

## 機能追加

- core 2.1基板のPSRAMを拡張メモリとして使えるようにしました。
  - 本体のメインRAMの上に、合計12MBまでをPSRAMで埋めます(内蔵2MBなら$200000〜$BFFFFFの10MB)。起動時に自動で検出し、SRAMのメモリ容量も更新します。
  - DMAC(内蔵SCSI、FDD、ADPCM)からも読み書きできます(FPGAがバススレーブとして応答します)。
  - 使うにはcore 2.1基板のQ4のドレインを本体のEXDTACK(IC34 pin 11側、R24のリード)へ配線する必要があります。配線がないときは起動時にそれを検出して拡張を無効にし、Web UIの追加メモリ欄に「使用できません」と出します。
  - Web UIのMPU設定に「追加メモリ」を追加しました(2MB + [なし/2/4/…/10]MB、V2.1基板のみ表示、変更は次のリセットから有効)。vmpu68.cfgでは`psram=`(`0`=使わない、`1`=12MBまで全部(既定)、`2`〜`10`=そのMB数)。`/api/status`に`psram`、`psram_present`、`onboard_mb`、`psram_mb`、`psram_cfg`を追加しました。

## 変更

- 起動画面の既定をOFFにしました(SDカードイメージのvmpu68.cfgをsramboot=0に。更新パッケージでは今のvmpu68.cfgの設定がそのまま残ります)。起動画面がOFFの設定なのにVMPU68の起動画面プログラムがSRAMに残っているときは、起動時に外します(他のソフトのSRAMプログラムには触りません)。
- Web UIの「再起動」ボタンは本体のリセットスイッチと同じ動作にしました(X68000だけを再起動し、Raspberry Piは再起動しません。数秒で戻り、追加メモリなどの設定変更もここで反映されます)。
- メインRAMの容量の設定を廃止しました(vmpu68.cfgの`ram=`、VMPU68.Xの`-m`とRAM SIZE表示)。容量は常に起動時に測定します。古いvmpu68.cfgの`ram=`は無視され、次の保存で消えます。
- SMI転送の説明文を改めました(SMIを使うとメモリアクセスが少し速くなります: 連続読み−8%、ブロック読み−15%、書込み−27%)。
- VMPU68.Xと起動画面の表示を整理しました。MPU行、vCLOCK/BUS CLOCK行、RAM(内蔵+PSRAMの内訳)/CACHE行、SPEED/SMI/JIT行の4行にし、HOST/BOOT SCREEN/RAM SIZEの表示をやめました。

## 添付ファイル
- `vmpu68-2.0.0.vpk` … 更新パッケージ。Web UIの「ファームウェア」から適用します(カーネル2.0.0 + FPGA 2.0.0)
- `vmpu68-sd-2.0.0.img.xz` / `vmpu68-sd-2.0.0.zip` … SDカードイメージ(初回用)
- `VMPU68.X` / `VMPU68.XDF` … Human68k側のツール
