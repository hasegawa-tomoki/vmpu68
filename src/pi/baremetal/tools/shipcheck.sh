#!/bin/bash
# shipcheck.sh <host> [出力ディレクトリ]: 出荷前の短時間チェック(1 枚あたり 1〜2 分)
#   X68000 に挿して Human68k が起動している状態で実行する。
#   1. 状態: FPGA 版・モックでない・RAM 容量が基板 (+PSRAM) と一致・PSRAM 有りなら EXDTACK・電圧不足なし
#   2. DMAC 転送(基板 RAM、PSRAM 有りなら ↔ PSRAM も、バースト/サイクルスチール)
#      ※ vfy は 68000 エミュレータを止めたままにし、サイクルスチール(限定速度の自動要求)は
#        CPU のバス活動が無いと進まないので、vfy より前に行う
#   3. VRAM: テキスト VRAM ×2、GVRAM を vfy
#   4. メイン RAM 全域(検出容量ぶん): ライトスルーに切り替えて 512 KB ずつ vfy(Human68k は壊れる)
#   5. ライトバックに戻してリセット、30 秒後に Human68k の復帰を確認(画面は xshot.py で保存)
set -u
H=${1:?使い方: shipcheck.sh <host> [出力ディレクトリ]}; OUT=${2:-.}
T=$(cd "$(dirname "$0")" && pwd)
con() { curl -s -m 90 "http://$H/api/con?cmd=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(" ".join(sys.argv[1:]), safe=""))' "$@")" | grep -viE 'ssid|wpa|psk|wi-?fi|wlan|passw|httpd' | tr -d '\r' | tail -1; }
t0=$(date +%s); el() { echo "[$(( $(date +%s) - t0 ))s] $*"; }
ng=0
el "状態"
ST=$(curl -s -m 6 "http://$H/api/status")
echo "$ST" | python3 -I -c "
import json,sys; d=json.load(sys.stdin)
print({k:d.get(k) for k in ('version','fpga_version','fpga_sum','hw','mock','ram_mb','onboard_mb','psram_mb','exdtack','bus_mhz','throttled','wb','temp_c')})
bad=[]
if d.get('mock'): bad.append('モックモード(FPGA 無応答)')
ob=d.get('onboard_mb') or 0; ps=d.get('psram_mb') or 0
if not ob: bad.append('基板 RAM 未検出')
if d.get('ram_mb')!=ob+ps: bad.append('RAM %s MB (基板 %s + PSRAM %s)' % (d.get('ram_mb'),ob,ps))
if ps and d.get('exdtack')!=1: bad.append('EXDTACK 未接続')
if d.get('throttled','0')!='00000000': bad.append('電圧不足/スロットル %s' % d.get('throttled'))
print('  NG: '+', '.join(bad) if bad else '  OK')
sys.exit(1 if bad else 0)" || ng=1
OB=$(echo "$ST" | python3 -I -c "import json,sys; print(json.load(sys.stdin).get('onboard_mb') or 0)")
PS=$(echo "$ST" | python3 -I -c "import json,sys; print(json.load(sys.stdin).get('psram_mb') or 0)")
EX=$(echo "$ST" | python3 -I -c "import json,sys; print(json.load(sys.stdin).get('exdtack'))")
TOTAL=$(( OB + PS ))
el "DMAC 転送(ch2、16384 ワード)"
SPECS=("0x100000 0x180000 基板→基板")
[ "$PS" != 0 ] && SPECS+=("0x100000 0x400000 基板→PSRAM" "0x400000 0x100000 PSRAM→基板" "0x400000 0x600000 PSRAM→PSRAM")
for spec in "${SPECS[@]}"; do
  set -- $spec
  for m in "" c; do r=$(con dmat $1 $2 16384 $m); echo "  $3 ${m:-burst}: ${r#*: }"; echo "$r" | grep -q 'CSR 81 CER 00' || ng=1; done
done
el "VRAM vfy"
for a in "0xE00000 16384 0" "0xE00000 16384 0x5555" "0xC00000 8192 0"; do r=$(con vfy $a); echo "  $r"; echo "$r" | grep -q 'seq-bad=0 bad=0 unstable=0 faults=0' || ng=1; done
el "メイン RAM ${TOTAL} MB vfy(ライトスルーに切替、512 KB ずつ)"
con wb 0 >/dev/null
for i in $(seq 0 $(( TOTAL * 2 - 1 ))); do
  r=$(con vfy $(printf 0x%X $(( i * 0x80000 ))) 0x40000 $(printf 0x%X $(( i + 1 ))))
  echo "$r" | grep -q 'seq-bad=0 bad=0 unstable=0 faults=0' || { ng=1; echo "  NG: $r"; }
done
el "  ${TOTAL} MB 全域 $([ $ng = 0 ] && echo OK || echo '不良あり(上の NG 行)')"
con wb 1 >/dev/null
el "リセット → Human68k 復帰待ち(30 秒)"
curl -s -m 10 "http://$H/api/reset" >/dev/null; sleep 30
[ -f "$T/xshot.py" ] && python3 -I "$T/xshot.py" "$OUT/shipcheck_$(date +%Y%m%d_%H%M%S).png" --tonly --host "$H" 2>/dev/null | tail -1
curl -s -m 6 "http://$H/api/status" | python3 -I -c "
import json,sys; d=json.load(sys.stdin); print('  ', {k:d.get(k) for k in ('ram_mb','exdtack','wb','fault','throttled')})
sys.exit(0 if (d.get('ram_mb')==$TOTAL and d.get('exdtack')==$( [ "$EX" = 1 ] && echo 1 || echo -1 ) and d.get('wb') and not d.get('fault')) else 1)" || ng=1
el "結果: $([ $ng = 0 ] && echo '合格' || echo '不合格')"
exit $ng
