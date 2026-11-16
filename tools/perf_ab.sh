#!/usr/bin/env bash
# =============================================================================
# perf_ab.sh — Henge 性能 A/B 定标基线（P1）
#
# 定位：把仓库里「已有、只读」的度量能力组织成可复跑的 A/B 定标脚本。
#   本脚本对仓库【纯只读】：不 make、不写 build/、不改源码、不提交 git。
#   只调用已经编译好的 build/test_bench 与 build/hengevm（若不存在则报错，
#   绝不自动构建）。结果文件写到仓库外的绝对路径（默认 /tmp），不污染工作区。
#
# -----------------------------------------------------------------------------
# 口径（metric）与含义 —— 务必先读懂再做 A/B，否则数字没有可比性
# -----------------------------------------------------------------------------
# [baseline] build/test_bench（tests/test_bench.c:63-64）打印 4 个微基准，行格式：
#   bench_calls  native 1.234 ms  jit 2.357 ms  1.91x  (123 dispatcher entries, 45 slow loads/stores)
#   - native ms / jit ms：同一段合成 ARM 代码分别用原生执行 / JIT 执行的最
#     快一轮耗时（程序内部跑 5 次取最小；首个 JIT run 含翻译已跳过，见
#     test_bench.c:49-61）。
#   - x = jit ms / native ms（JIT 相对原生的倍率，【越小越好】）。本机参考
#     基线：bench_calls 1.91x、bench_mem 2.42x、bench_dispatch 1.05x、
#     bench_loop 1.98x。x 受 CPU 频率、ASLR/缓存、宿主调度影响，必须多次
#     取均值/最小值，且与 A/B 在同机同负载下比较。
#   - dispatcher entries / slow loads/stores：该轮 JIT 期间进入派发器次数、
#     走慢路径的访存次数，用于解释 x 的成因，不单独作为优劣判据。
#
# 【重要局限】微基准只覆盖 4 个合成代码形状（calls / mem / dispatch / loop），
#   在 EL0、无 MMU 争用、无设备 MMIO、无多 CPU / TLB flush / SMC / 中断 /
#   图形、无真实 macOS 内核代码分布。它【不覆盖真实 macOS 负载】，不能代表
#   hengevm 跑 guest 的整机性能；只能用作同一提交、同一台机器上 JIT 改动的
#   快速回归信号。真实负载请用下面的 ab 模式（hengevm --stats）。
#
# [ab] build/hengevm --stats N 的 stats 主行（core/dispatch.c:590-732），
#   N 为统计间隔秒数（dispatch.c:583 以 24MHz tick 换算）。本脚本采集指标：
#   - blocks_mps    : blocks M/s，派发器执行的基本块吞吐（【越大越好】）
#   - translated_ps : translated/s，每秒新翻译块数（重翻译多则偏大，偏小好）
#   - translate_pct : 翻译耗时占间隔的百分比（【越小越好】）
#   - cpu_ran_pct   : "cpu thread ran % of the interval"，CPU 线程真正被宿主
#                     调度运行的比例（dispatch.c:610；越低说明宿主抢占越严重，
#                     该值同时是其它速率指标可信度的置信指示，越大越好）
#   - flushes_ps    : flushes/s，翻译缓存整体刷新速率（【越小越好】）
#   - entries_mps   : "entries M/s"，进入派发器的速率（dispatch.c:714；越大越好）
#   这些是「间隔速率」，受宿主调度与负载波动影响；paired-round（A/B 交替、
#   同一轮内相邻配对）用于抵消机器漂移。
#
# A/B 入口选择：Mac 侧 HV_INPUT_FILE=path 支持运行时命令 `knob NAME VALUE`
#   （host/main.c:591-595），它调用 hv_knob_set（core/machine.c:30-39）直接改
#   hv_knob[] 并触发 full flush —— 同一进程内切换 A/B、两侧都经历同样的
#   flush 预热，是配对对照的正确入口。本脚本采用该方式。
#   环境变量方式（knobs_init，machine.c:24-28）只在进程启动时读取，且
#   test_bench 走 hv_machine_init（machine.c:41）不读 knob（仅 HV_TLBT 例外，
#   machine.c:56），因此不作为主路径；如已有用环境变量驱动的历史日志，可用
#   本脚本的离线 --stats-log/--plan 复算统计。
#   合法 knob 名（machine.c:22）：见下方 KNOWN_KNOBS。
#
# paired-round 统计定义：
#   A = 基线配置（默认把 B 涉及的每个 knob 置 0，可用 --base NAME VALUE 覆盖）
#   B = 待测配置（--knob NAME VALUE，可重复，构成一组组合）
#   每轮按 A→B 顺序各采一个窗口；段观测 = 窗口内各 stats 间隔该指标的均值。
#   输出：A/B 各自的跨轮均值与最小值；diff = B - A 的跨轮均值/最小/最大与
#   成功配对轮数。diff 的「好/坏」符号取决于指标方向（见上，dir 列 up/down）。
#
# -----------------------------------------------------------------------------
# 其它局限与前提
#   - ab 实时模式需要真实的 --rom/--disk/--aux/--ecid 镜像且 guest 能起来；
#     脚本不假设镜像存在，缺失即明确报错并给使用提示，不静默跳过。
#   - tests/test_devices.c:15 硬编码 "/Volumes/macOS Storage/husk-work/hengevm"
#     卷，`make test` 可能因此失败；本脚本不运行 make test，也不假装它可跑。
#   - 每次 knob 切换都会 full flush，--warmup 必须足够长让重翻译稳定；
#     --window 至少要有 2 个 stats 间隔，窗口内负载需稳定可复现，否则
#     paired diff 无意义。
#   - 结果带 UTC 时间戳、epoch、git HEAD、是否 dirty、uname、芯片/核心数，
#     便于跨机器/跨提交复跑对比；git 状态只读，不修改、不提交。
# =============================================================================
set -euo pipefail
# macOS 自带 bash 3.2 会把 "$VAR" 后紧跟的多字节 UTF-8 字符（如中文全角括号）
# 并入变量名，在 set -u 下误报 unbound variable。固定 C locale：变量名在 ASCII
# 边界终止，且 CSV 数值小数点恒为 "."、字段解析与排序结果确定。中文字符串按
# 原字节输出，终端仍按 UTF-8 正常显示。
export LC_ALL=C LANG=C

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BENCH_DEFAULT="$REPO/build/test_bench"
HENGEVM_DEFAULT="$REPO/build/hengevm"

# core/machine.c:22 —— 运行时 knob 名的唯一权威列表
KNOWN_KNOBS="HV_NO_RAS HV_SUPERBLOCKS HV_GROUPS HV_WFI_SPIN HV_FLUSH HV_K1 HV_K2 HV_K3 HV_TLBT HV_JIT_CAP HV_RECHECK HV_SYNC_WAIT HV_SWITCH_FLUSH HV_RANGE_DROP HV_MOVIMM HV_PREDSTAT HV_WALK_LOG HV_HOIST_CHECK HV_IJC_PAGES HV_DNS_PROXY HV_WALK_CACHE"

# ---- 元数据（只读采集） -----------------------------------------------------
TS_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TS_EPOCH="$(date +%s)"
GIT_HEAD="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo 'unknown(not-a-git-repo)')"
GIT_DIRTY="$(git -C "$REPO" status --porcelain 2>/dev/null | grep -q . && echo yes || echo no)"
UNAME="$(uname -srm)"
case "$(uname -s)" in
  Darwin)
    CHIP="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
    CORES="$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo unknown)" ;;
  *)
    CHIP="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^[[:space:]]*//' || echo unknown)"
    CORES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo unknown)" ;;
esac

die()  { echo "错误: $*" >&2; exit 1; }
note() { echo "[perf_ab] $*" >&2; }

is_knob() { case " $KNOWN_KNOBS " in *" $1 "*) return 0 ;; esac; return 1; }
is_posint() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 > 0 )); }

# 结果路径：必须绝对路径、必须在仓库之外（避免污染 git 工作区）
resolve_out() {
  if [[ -z "$OUT" ]]; then OUT="/tmp/perf_ab_${MODE}_${TS_EPOCH}.csv"; fi
  [[ "$OUT" = /* ]] || die "结果路径必须是绝对路径: '$OUT'（例如 /tmp/perf_ab.csv）"
  case "$OUT" in
    "$REPO"|"$REPO"/*) die "拒绝把结果写入仓库目录（避免污染 git 工作区）: $OUT
  请改用仓库外的绝对路径，例如 /tmp/perf_ab.csv" ;;
  esac
  mkdir -p "$(dirname "$OUT")"
  STEM="${OUT%.*}"
}

write_meta() {
  printf '# perf_ab result\n'
  printf '# mode: %s\n' "$MODE"
  printf '# timestamp_utc: %s\n' "$TS_UTC"
  printf '# timestamp_epoch: %s\n' "$TS_EPOCH"
  printf '# git_head: %s\n' "$GIT_HEAD"
  printf '# git_dirty: %s\n' "$GIT_DIRTY"
  printf '# uname: %s\n' "$UNAME"
  printf '# chip: %s\n' "$CHIP"
  printf '# cores: %s\n' "$CORES"
  printf '# repo: %s\n' "$REPO"
  printf '# note: 口径与局限见脚本头部注释 / help 输出；本结果由只读度量产生\n'
}

# =============================================================================
# baseline：跑 test_bench N 次，逐轮解析 4 项数值，写 CSV + 可读表 + 跨轮统计
# =============================================================================
# sed -E 把 test_bench 的 printf 行规整为 CSV：
#   name,native_ms,jit_ms,x,entries,slow,tail(WRONG RESULT 等)
BENCH_RE='s/^([A-Za-z0-9_]+)[[:space:]]+native[[:space:]]+([0-9.]+)[[:space:]]*ms[[:space:]]+jit[[:space:]]+([0-9.]+)[[:space:]]*ms[[:space:]]+([0-9.]+)x[[:space:]]+\(([0-9]+)[[:space:]]+dispatcher[[:space:]]+entries,[[:space:]]+([0-9]+)[[:space:]]+slow[[:space:]]+loads\/stores\)(.*)$/\1,\2,\3,\4,\5,\6,\7/p'

cmd_baseline() {
  local rounds=5 bench="$BENCH_DEFAULT" raw r rc=0 parsed cnt
  while (($#)); do
    case "$1" in
      -n|--rounds) [[ $# -ge 2 ]] || die "--rounds 需要一个正整数"; is_posint "$2" || die "--rounds 必须是正整数: $2"; rounds="$2"; shift 2 ;;
      -o|--out)    [[ $# -ge 2 ]] || die "--out 需要一个路径"; OUT="$2"; shift 2 ;;
      --bench)     [[ $# -ge 2 ]] || die "--bench 需要一个路径"; bench="$2"; shift 2 ;;
      -h|--help)   cmd_help; exit 0 ;;
      *) die "baseline: 未知参数 '$1'（用 help 查看用法）" ;;
    esac
  done
  resolve_out

  [[ -x "$bench" ]] || die "缺少可执行的 test_bench: $bench
  请先自行构建（本脚本不执行构建、不写 build/）：
      make -C '$REPO' build/test_bench && build/test_bench
  然后用 --bench PATH 指向它，或把已编译二进制放到 build/test_bench。"

  note "baseline: $rounds 轮 × 4 个微基准，二进制 $bench"
  write_meta > "$OUT"
  printf 'round,bench,native_ms,jit_ms,x,dispatcher_entries,slow_loads_stores,flag\n' >> "$OUT"
  raw="$STEM.bench.raw"
  for ((r=1; r<=rounds; r++)); do
    # 清掉 HV_DUMP，保证 test_bench 不写任何文件（纯只读于仓库）
    rc=0
    env -u HV_DUMP "$bench" > "$raw" 2>/dev/null || rc=$?
    if (( rc != 0 && rc != 1 )); then die "test_bench 第 $r 轮异常退出 (rc=$rc)，请检查二进制/环境"; fi
    if grep -q 'WRONG RESULT' "$raw"; then
      die "test_bench 第 $r 轮报告 WRONG RESULT（微基准结果自校验失败），本轮数据不可信，已中止。
  原始输出: $raw"
    fi
    parsed="$(sed -nE "$BENCH_RE" "$raw")"
    cnt="$(printf '%s\n' "$parsed" | awk 'NF{c++} END{print c+0}')"
    (( cnt == 4 )) || die "第 $r 轮只解析到 $cnt 行（期望 4）。test_bench 输出格式可能已变化，
  请核对 tests/test_bench.c:63-64 与本脚本 BENCH_RE。原始输出: $raw"
    printf '%s\n' "$parsed" | awk -F, -v r="$r" -v OFS=',' '{ print r,$1,$2,$3,$4,$5,$6,$7 }' >> "$OUT"
  done
  rm -f "$raw"

  echo >&2
  echo "== baseline 逐轮结果（x 越小越好；CSV: $OUT）==" >&2
  awk '!/^#/' "$OUT" | column -t -s ',' >&2
  echo >&2
  echo "== 每个 bench 的 x 跨轮统计 ==" >&2
  printf '%-15s %10s %10s %10s %8s\n' bench x_mean x_min x_max rounds >&2
  awk -F, '
    /^#/ { next } !seen { seen=1; next }
    { b=$2; x=$5+0; n[b]++; s[b]+=x; if(!(b in mn)||x<mn[b])mn[b]=x; if(!(b in mx)||x>mx[b])mx[b]=x }
    END { for (b in n) printf "%-15s %10.3f %10.3f %10.3f %8d\n", b, s[b]/n[b], mn[b], mx[b], n[b] }
  ' "$OUT" | sort >&2
  note "baseline 完成：$OUT"
}

# =============================================================================
# stats 解析：把 hengevm stderr 日志 + 段计划(plan) 规整成长表记录
#   plan(CSV, 无表头): seg,label,round,start,end —— [start,end) 是日志行号(1-based)
#   输出(长表): label,round,metric,value —— 每个 stats 间隔每个指标一行
#   只认主行 ^stats、从属行 "cpu thread ran" 与 "entries"；段外行(warmup)丢弃。
# =============================================================================
stats_records() {
  local log="$1" plan="$2"
  awk -v PF="$plan" '
    function toks(line, a,    m, t, i, k) {
      m = split(line, t, /[[:space:]]+/); i = 0;
      for (k = 1; k <= m; k++) if (t[k] != "") a[++i] = t[k];
      return i;
    }
    function strip(s) { gsub(/[^0-9.\-]/, "", s); return (s == "" ? "" : s + 0); }
    function after(a, n, key,    i) { for (i = 1; i <= n; i++) if (a[i] == key) return a[i+1]; return ""; }
    function emit(    i, m, v, nm) {
      if (!cur) return;
      nm = split("blocks_mps,translated_ps,translate_pct,cpu_ran_pct,flushes_ps,entries_mps", mo, ",");
      for (i = 1; i <= nm; i++) { m = mo[i]; v = cv[m]; if (v != "") print curlab "," currnd "," m "," v; }
      cur = 0; delete cv;
    }
    BEGIN { FS = ","; print "label,round,metric,value"; }
    FILENAME == PF {
      if ($1 ~ /^#/ || $1 == "seg") next;
      s = $4 + 0; e = $5 + 0; lab = $2; rnd = $3;
      for (L = s; L < e; L++) { owner[L] = lab; rnda[L] = rnd; }
      next;
    }
    {
      ln = FNR; lab = owner[ln];
      if (lab == "") next;                       # warmup / 段外行：丢弃，不静默造数
      if ($0 ~ /^stats /) {
        emit();
        n = toks($0, f);
        cur = 1; curlab = lab; currnd = rnda[ln];
        cv["blocks_mps"]    = strip(after(f, n, "blocks"));       # "12.34M/s,"
        cv["translated_ps"] = strip(after(f, n, "translated"));   # "5678/s"
        cv["flushes_ps"]    = strip(after(f, n, "flushes"));      # "3/s"
        tp = "";
        for (i = 1; i <= n; i++) if (f[i] == "of") { tp = strip(f[i-1]); break; }  # "30% of time,"
        cv["translate_pct"] = tp;
      }
      else if ($0 ~ /^[[:space:]]*cpu thread ran / && cur) {
        n = toks($0, f); cv["cpu_ran_pct"] = strip(after(f, n, "ran"));   # "98%"
      }
      else if ($0 ~ /^[[:space:]]*entries / && cur) {
        n = toks($0, f); cv["entries_mps"] = strip(after(f, n, "entries")); # "45.67M/s:"
      }
    }
    END { emit(); }
  ' "$plan" "$log"
}

# =============================================================================
# ab_report：长表记录 -> A/B 均值/最小值 + paired diff 统计（CSV 输出到 stdout）
# =============================================================================
ab_report() {
  awk '
    BEGIN { FS = ","; OFS = "," }
    /^#/ { next } NR == 1 && $1 == "label" { next }
    { lab=$1; rnd=$2; m=$3; v=$4+0; k=lab SUBSEP rnd SUBSEP m; ss[k]+=v; sn[k]++ }
    END {
      for (k in ss) {                       # 段观测 = 段内各间隔该指标的均值
        split(k, p, SUBSEP);
        pv[p[2] SUBSEP p[3] SUBSEP p[1]] = ss[k]/sn[k];
        metrics[p[3]] = 1; rounds[p[2]] = 1;
      }
      for (k in pv) {                       # label+metric 跨轮：均值 / 最小 / 最大
        split(k, p, SUBSEP);                # round, metric, label
        lm = p[3] SUBSEP p[2]; v = pv[k];
        if (!(lm in ln)) { ls[lm]=0; lmin[lm]=v; lmax[lm]=v; ln[lm]=0; }
        ls[lm]+=v; ln[lm]++;
        if (v<lmin[lm]) lmin[lm]=v; if (v>lmax[lm]) lmax[lm]=v;
      }
      for (r in rounds) for (m in metrics) {  # paired diff = B - A，按轮配对
        ka = r SUBSEP m SUBSEP "A"; kb = r SUBSEP m SUBSEP "B";
        if ((ka in pv) && (kb in pv)) {
          d = pv[kb] - pv[ka];
          if (!(m in dn)) { ds[m]=0; dmin[m]=d; dmax[m]=d; dn[m]=0; }
          ds[m]+=d; dn[m]++;
          if (d<dmin[m]) dmin[m]=d; if (d>dmax[m]) dmax[m]=d;
        }
      }
      n = split("blocks_mps,translated_ps,translate_pct,cpu_ran_pct,flushes_ps,entries_mps", mo, ",");
      split("up,down,down,up,down,up", dir, ",");
      print "metric,dir,A_mean,A_min,B_mean,B_min,diff_mean,diff_min,diff_max,paired_rounds";
      for (i = 1; i <= n; i++) {
        m = mo[i]; la = "A" SUBSEP m; lb = "B" SUBSEP m;
        am   = (la in ln) ? sprintf("%.3f", ls[la]/ln[la]) : "";
        amin = (la in ln) ? sprintf("%.3f", lmin[la])      : "";
        bm   = (lb in ln) ? sprintf("%.3f", ls[lb]/ln[lb]) : "";
        bmin = (lb in ln) ? sprintf("%.3f", lmin[lb])      : "";
        dm   = (m  in dn) ? sprintf("%.3f", ds[m]/dn[m])  : "";
        dmi  = (m  in dn) ? sprintf("%.3f", dmin[m])      : "";
        dma  = (m  in dn) ? sprintf("%.3f", dmax[m])      : "";
        pr   = (m  in dn) ? dn[m]                          : 0;
        print m, dir[i], am, amin, bm, bmin, dm, dmi, dma, pr;
      }
    }
  ' "$1"
}

# 查 --base 里对某个 knob 的覆盖值，缺省 0
base_val() {
  local name="$1" l k x v=""
  while IFS= read -r l; do
    [[ -z "$l" ]] && continue
    read -r k x <<< "$l"
    if [[ "$k" == "$name" ]]; then v="$x"; break; fi
  done <<< "$BASE_OVERRIDE"
  printf '%s' "${v:-0}"
}

cmd_ab() {
  local rounds=3 interval=2 warmup=3 window=6 startup=15
  local rom="" disk="" aux="" ecid="" hengevm="$HENGEVM_DEFAULT"
  local stats_log="" plan=""
  local BKNOBS="" BASE_OVERRIDE="" name val l
  while (($#)); do
    case "$1" in
      --knob)  [[ $# -ge 3 ]] || die "--knob 需要 NAME VALUE"; name="$2"; val="$3";
               is_knob "$name" || die "未知 knob: '$name'
  合法 knob 名（core/machine.c:22）: $KNOWN_KNOBS";
               [[ "$val" =~ ^-?[0-9]+$ ]] || die "knob 值必须是整数: '$val'";
               BKNOBS+="$name $val"$'\n'; shift 3 ;;
      --base)  [[ $# -ge 3 ]] || die "--base 需要 NAME VALUE"; name="$2"; val="$3";
               is_knob "$name" || die "未知 knob(base): '$name'（合法名见 help）";
               [[ "$val" =~ ^-?[0-9]+$ ]] || die "base 值必须是整数: '$val'";
               BASE_OVERRIDE+="$name $val"$'\n'; shift 3 ;;
      -r|--rounds)        [[ $# -ge 2 ]] || die "--rounds 需要正整数"; is_posint "$2" || die "--rounds 必须正整数"; rounds="$2"; shift 2 ;;
      --stats-interval)   [[ $# -ge 2 ]] || die "--stats-interval 需要正整数"; is_posint "$2" || die "--stats-interval 必须正整数"; interval="$2"; shift 2 ;;
      --warmup)           [[ $# -ge 2 ]] || die "--warmup 需要正整数"; is_posint "$2" || die "--warmup 必须正整数"; warmup="$2"; shift 2 ;;
      --window)           [[ $# -ge 2 ]] || die "--window 需要正整数"; is_posint "$2" || die "--window 必须正整数"; window="$2"; shift 2 ;;
      --startup-wait)     [[ $# -ge 2 ]] || die "--startup-wait 需要正整数"; is_posint "$2" || die "--startup-wait 必须正整数"; startup="$2"; shift 2 ;;
      --rom)    [[ $# -ge 2 ]] || die "--rom 需要路径"; rom="$2"; shift 2 ;;
      --disk)   [[ $# -ge 2 ]] || die "--disk 需要路径"; disk="$2"; shift 2 ;;
      --aux)    [[ $# -ge 2 ]] || die "--aux 需要路径"; aux="$2"; shift 2 ;;
      --ecid)   [[ $# -ge 2 ]] || die "--ecid 需要数值"; ecid="$2"; shift 2 ;;
      --hengevm) [[ $# -ge 2 ]] || die "--hengevm 需要路径"; hengevm="$2"; shift 2 ;;
      --stats-log) [[ $# -ge 2 ]] || die "--stats-log 需要路径"; stats_log="$2"; shift 2 ;;
      --plan)   [[ $# -ge 2 ]] || die "--plan 需要路径"; plan="$2"; shift 2 ;;
      -o|--out) [[ $# -ge 2 ]] || die "--out 需要路径"; OUT="$2"; shift 2 ;;
      -h|--help) cmd_help; exit 0 ;;
      *) die "ab: 未知参数 '$1'（用 help 查看用法）" ;;
    esac
  done
  resolve_out

  [[ -n "$BKNOBS" ]] || die "ab 需要至少一个 --knob NAME VALUE（B 配置）。例如 --knob HV_SUPERBLOCKS 1"
  (( window >= 2*interval )) || die "--window($window) 至少要 2 个 --stats-interval($interval)，否则窗口内可能没有可配对的 stats 主行"
  (( warmup >= interval ))   || die "--warmup($warmup) 至少要有 1 个 --stats-interval($interval)，让 full flush 后重翻译稳定"

  local records="$STEM.records.csv" log="$STEM.stats.log" planf="$STEM.plan.csv" input="$STEM.input.txt"

  if [[ -n "$stats_log" ]]; then
    # ---- 离线复跑：用已有 stats 日志 + 段计划重算统计，不启动 hengevm、不需镜像 ----
    [[ -n "$plan" ]] || die "离线模式给了 --stats-log 但缺少 --plan FILE。
  plan 由实时模式生成（$planf），格式: seg,label,round,start,end"
    [[ -r "$stats_log" ]] || die "stats 日志不可读: $stats_log"
    [[ -r "$plan" ]]      || die "plan 文件不可读: $plan"
    log="$stats_log"; planf="$plan"
    note "ab 离线复跑：解析 $stats_log + $planf（不启动 hengevm）"
  else
    # ---- 实时采集：HV_INPUT_FILE 运行时注入 knob，单进程内 A/B 配对 ----
    [[ -x "$hengevm" ]] || die "缺少可执行的 hengevm: $hengevm
  请先自行构建（本脚本不执行构建、不写 build/），或用 --hengevm PATH 指向已编译二进制。"
    [[ -n "$rom" && -n "$disk" && -n "$aux" ]] || die "ab 实时模式缺少镜像参数：需要 --rom/--disk/--aux（--ecid 建议一并给出）。
  示例：
    $0 ab --knob HV_SUPERBLOCKS 1 -r 3 \\
        --rom /path/AVPBooter.vmapple2.bin --disk /path/disk.img \\
        --aux /path/auxiliary.bin --ecid 12345 -o /tmp/ab.csv
  若只有历史日志，改用离线复跑：--stats-log LOG --plan PLAN -o /tmp/ab.csv
  （注意：tests/test_devices.c:15 硬编码的卷可能不存在，本脚本不假设任何镜像存在）"
    local f
    for f in "$rom" "$disk" "$aux"; do
      [[ -f "$f" && -r "$f" ]] || die "镜像文件不存在或不可读: $f
  请提供真实存在的 --rom/--disk/--aux 镜像；脚本不会假装它可跑。"
    done
    [[ "$ecid" =~ ^[0-9]+$ ]] || die "--ecid 必须是非负整数（当前: '${ecid:-<未给>}'）"

    : > "$input"; : > "$log"; : > "$planf"
    note "启动 hengevm（--stats ${interval}s，startup-wait ${startup}s）… 日志: $log"
    HV_INPUT_FILE="$input" "$hengevm" \
        --rom "$rom" --disk "$disk" --aux "$aux" --ecid "$ecid" \
        --stats "$interval" 2> "$log" &
    local pid=$! seg=0 r lab start end k x
    sleep "$startup"
    if ! kill -0 "$pid" 2>/dev/null; then
      die "hengevm 启动后已退出（可能镜像不匹配/参数错误）。请检查日志: $log"
    fi

    for ((r=1; r<=rounds; r++)); do
      for lab in A B; do
        # 注入该段配置：A=基线(默认0或--base覆盖)，B=待测(--knob)
        while IFS= read -r l; do
          [[ -z "$l" ]] && continue
          read -r k x <<< "$l"
          if [[ "$lab" == A ]]; then
            printf 'knob %s %s\n' "$k" "$(base_val "$k")" >> "$input"
          else
            printf 'knob %s %s\n' "$k" "$x" >> "$input"
          fi
        done <<< "$BKNOBS"
        sleep "$warmup"                       # 丢弃 full flush 后的重翻译预热
        start="$(awk 'END{print NR}' "$log")"
        sleep "$window"
        end="$(awk 'END{print NR}' "$log")"
        printf '%d,%s,%d,%d,%d\n' "$seg" "$lab" "$r" "$start" "$end" >> "$planf"
        note "  round $r / $lab : 日志行 [$start,$end)"
        (( seg++ ))
      done
    done

    # 优雅停止自己启动的进程（SIGTERM -> hv_vm_stop，host/main.c:34-37）
    kill -TERM "$pid" 2>/dev/null || true
    for k in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    note "采集完成；原始日志 $log、plan $planf、input $input 已保留，可用于离线复跑"
  fi

  stats_records "$log" "$planf" > "$records"
  local nrec
  nrec="$(awk 'NR>1{c++} END{print c+0}' "$records")"
  (( nrec > 0 )) || die "stats 日志里没有解析到任何段内 stats 主行：
  log=$log plan=$planf
  常见原因：--startup-wait/--warmup 太短 guest 未起来、--window 内无 stats 间隔、
  或日志/ plan 不配套。请检查 $log 内容（不静默跳过）。"

  write_meta > "$OUT"
  printf '# ab_config: rounds=%s interval=%ss warmup=%ss window=%ss startup=%ss\n' "$rounds" "$interval" "$warmup" "$window" "$startup" >> "$OUT"
  printf '# ab_knobs(B): %s\n' "$(printf '%s' "$BKNOBS" | tr '\n' ';')" >> "$OUT"
  printf '# ab_base(A): (B 涉及 knob 默认置 0，--base 覆盖: %s)\n' "$(printf '%s' "$BASE_OVERRIDE" | tr '\n' ';')" >> "$OUT"
  printf '# ab_diff_definition: diff = B - A（方向 dir: up=越大越好, down=越小越好）\n' >> "$OUT"
  printf '# ab_source_log: %s\n# ab_source_plan: %s\n' "$log" "$planf" >> "$OUT"
  ab_report "$records" >> "$OUT"

  echo >&2
  echo "== ab paired-round 统计（diff = B - A）==" >&2
  awk '!/^#/' "$OUT" | column -t -s ',' >&2
  echo >&2
  echo "说明：A/B 为跨轮均值/最小值；diff_* 为逐轮 (B-A) 的均值/最小/最大；" >&2
  echo "      paired_rounds 为成功配对轮数（应等于 --rounds，少则说明有段无数据）。" >&2
  echo "      dir=up 的指标 diff>0 更好，dir=down 的指标 diff<0 更好。" >&2
  note "ab 完成：$OUT（记录长表: $records）"
}

# =============================================================================
# help
# =============================================================================
cmd_help() {
  cat <<'EOF'
perf_ab.sh — Henge 性能 A/B 定标基线（对仓库纯只读：不 make / 不写 build/ / 不改源码 / 不提交 git）

用法：
  tools/perf_ab.sh <mode> [选项...]
  mode: baseline | ab | help

── baseline ──────────────────────────────────────────────────────────────
  跑已编译的 build/test_bench N 次，逐轮解析 4 个微基准的
  native ms / jit ms / x / dispatcher entries / slow loads/stores，
  输出 CSV + 可读表 + 每个 bench 的 x 跨轮均值/最小值，写到结果文件。
  选项： -n|--rounds N(默认5)  -o|--out ABS_PATH  --bench PATH
  例：
    tools/perf_ab.sh baseline -n 5 -o /tmp/henge_baseline.csv

── ab ────────────────────────────────────────────────────────────────────
  对 knob 列表做 A/B paired-round 对比。默认用 HV_INPUT_FILE 运行时注入
  `knob NAME VALUE`（host/main.c:591-595 -> hv_knob_set 触发 full flush），
  单进程内 A→B 交替，采集 hengevm --stats 主行指标并给统计。
  A=基线（B 涉及的 knob 默认置 0，可用 --base 覆盖），B=待测（--knob，可重复）。
  选项：
    --knob NAME VALUE       B 配置（可重复，构成组合）；NAME 必须属下方合法名
    --base NAME VALUE       A 配置里对某 knob 的覆盖（默认 0）
    -r|--rounds R(默认3)   配对轮数
    --stats-interval I(默认2)  --stats 秒数（dispatch.c 以 24MHz tick 换算）
    --warmup S(默认3)        每段切换后丢弃的预热秒数（>= I）
    --window S(默认6)        每段采集窗口秒数（>= 2*I）
    --startup-wait S(默认15) 启动后等待 guest 起来的秒数
    --rom/--disk/--aux/--ecid  hengevm 必需镜像与 ECID（文件必须真实存在）
    --hengevm PATH          覆盖 build/hengevm
    --stats-log LOG --plan PLAN  离线复跑：用已有日志+计划重算统计（不启动 hengevm）
    -o|--out ABS_PATH       结果文件（默认 /tmp/perf_ab_ab_<epoch>.csv）
  例（实时，需真实镜像）：
    tools/perf_ab.sh ab --knob HV_SUPERBLOCKS 1 --knob HV_GROUPS 1 -r 3 \
        --rom /path/AVPBooter.vmapple2.bin --disk /path/disk.img \
        --aux /path/auxiliary.bin --ecid 12345 -o /tmp/ab.csv
  例（离线复跑，无需镜像）：
    tools/perf_ab.sh ab --knob HV_SUPERBLOCKS 1 \
        --stats-log /tmp/ab.stats.log --plan /tmp/ab.plan.csv -o /tmp/ab_recalc.csv
  实时模式会在结果文件旁保留 .stats.log / .plan.csv / .input.txt / .records.csv，
  供离线复跑与审查。

── 合法 knob 名（core/machine.c:22）────────────────────────────────────
  HV_NO_RAS HV_SUPERBLOCKS HV_GROUPS HV_WFI_SPIN HV_FLUSH HV_K1 HV_K2
  HV_K3 HV_TLBT HV_JIT_CAP HV_RECHECK HV_SYNC_WAIT HV_SWITCH_FLUSH

── 口径 / 指标方向 ──────────────────────────────────────────────────────
  baseline: x = jit ms / native ms，越小越好（本机参考 1.91/2.42/1.05/1.98）。
  ab stats: blocks_mps↑ translated_ps↓ translate_pct↓ cpu_ran_pct↑
            flushes_ps↓ entries_mps↑  （dir: up=越大越好, down=越小越好）
  diff = B - A（逐轮配对后取均值/最小/最大）。

── 局限（务必阅读）─────────────────────────────────────────────────────
  * 微基准只测 4 个合成代码形状，不覆盖真实 macOS 负载（无设备/多CPU/TLB
    flush/SMC/中断/图形），只能作同机同提交的 JIT 回归信号。
  * ab 依赖真实镜像且 guest 能起来；脚本不假设镜像存在，缺失即报错。
  * tests/test_devices.c:15 硬编码卷 /Volumes/macOS Storage/husk-work/hengevm
    可能不存在，make test 可能失败；本脚本不运行 make test，也不假装它可跑。
  * knob 切换触发 full flush，warmup 必须足够；窗口内负载需稳定可复现，
    否则 paired diff 无意义。结果是「间隔速率」，受宿主调度影响（看 cpu_ran_pct）。
  * 结果默认写 /tmp，且拒绝写入仓库目录；带时间戳/git HEAD/uname/芯片/核心数。
  * 不运行任何会写 build/ 的构建命令；缺 test_bench/hengevm 只会提示先构建。
EOF
}

# =============================================================================
# dispatch
# =============================================================================
MODE="help"
(($#)) && { MODE="$1"; shift; }
case "$MODE" in
  baseline) cmd_baseline "$@" ;;
  ab)       cmd_ab "$@" ;;
  help|-h|--help|'') cmd_help ;;
  *) die "未知模式 '$MODE'（可用: baseline | ab | help）" ;;
esac
