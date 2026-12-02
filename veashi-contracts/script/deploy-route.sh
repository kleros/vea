#!/usr/bin/env bash
# Shell tracing would print every command and expansion: refused before anything runs.
[[ $- != *x* ]] || { echo "❌ shell tracing is on (bash -x, set -x or xtrace in SHELLOPTS): run without it" >&2; exit 1; }
set -euo pipefail

# Deploys, wires and hands over one Hashi route: reporters on the reporter chain, adapters on the adapter chain.
# Every step is a forge script; the README lists the same steps as plain forge commands.
#
#   deploy:          --hashi --lz --vea --ccip --debridge --axelar --cctp (any of them)
#   --set-dispatcher point every reporter of the route at DISPATCHER_ADDRESS
#   --handover       move every governed contract of the route to GOVERNOR_ADDRESS
#   --check-cctp     read the recorded CCTP pair on both chains (no signer, no forge, nothing sent)
#
# Signing (README, Signing): DEPLOYER_KEY from the shell or .env (no signer flag), or DEPLOYER_ADDRESS with exactly
# one of --account <name>, --keystore <file> (each with an optional --password-file <file>) or --unlocked (anvil).

# Relative signer paths are taken from the caller's directory, not ROOT.
CALLER_PWD="$PWD"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# ----------------------------
# Defaults
# ----------------------------
USE_HASHI=false # for deploying Hashi contracts
USE_LZ=false
USE_VEA=false
USE_CCIP=false
USE_DEBRIDGE=false
USE_AXELAR=false
USE_CCTP=false

MODE_SET_DISPATCHER=false
MODE_HANDOVER=false
MODE_CHECK_CCTP=false
NO_VERIFY=false

# Signer: raw (DEPLOYER_KEY, no flag), account, keystore or unlocked. Each flag is counted so a repeat is refused.
ACCOUNT_NAME=""
KEYSTORE_PATH=""
PASSWORD_FILE=""
N_ACCOUNT=0
N_KEYSTORE=0
N_UNLOCKED=0
N_PASSWORD_FILE=0

REPORTER_CHAIN=""
ADAPTER_CHAIN=""

# Gas estimate multipliers (percent). Foundry's default is 130.
# forge script derives gas from a LOCAL simulation using standard EVM pricing.
# Chains that reprice execution (e.g. Tempo TIP-1000: 1000 gas/byte deployment,
# 250k per new storage slot) need this raised or every deploy dies out-of-gas at
# exactly the estimated limit. Measured on Tempo: real/estimated = 3.75x.
# Set per side, because a high multiplier raises the gas LIMIT, and the deployer
# must hold enough balance to cover that limit up front.
REPORTER_GAS_MULT=""
ADAPTER_GAS_MULT=""

# Priority fee (tip) per side, in wei; empty: forge's own estimate. forge estimates the tip from the chain's fee
# history (a percentile of recent blocks' tips), so on a chain where a few high bidders skew that history every
# transaction pays their tip. With a value, every broadcasting forge call on that side gets --priority-gas-price.
REPORTER_PRIORITY_FEE=""
ADAPTER_PRIORITY_FEE=""

# Max fee per gas per side, in wei; empty: forge's own, 2 x base fee + its tip estimate (not the tip given above). The
# node wants gas limit x max fee up front for each transaction, so a skewed estimate raises the balance a step needs.
# With a value, every broadcasting forge call on that side gets --with-gas-price.
REPORTER_MAX_FEE=""
ADAPTER_MAX_FEE=""

# Chains known to need a raised multiplier, by chain id.
# Must equal the chains _isRepricedChain() accepts in script/helpers/DestinationGas.sol (today TEMPO_CHAIN_ID = 4217):
# keep both in sync.
# Tempo (TIP-1000) measured requirement vs Foundry's local estimate:
#   contract deploy        3.75x
#   single-SSTORE setter   ~7.0x   (250k per NEW storage slot, vs 20k standard)
#   setConfig w/ 3 DVNs    ~9.7x   (writes several new slots)
# 1200 covers the worst case with margin. A high limit is nearly free here:
# Tempo gas is ~$6.6e-10/gas, so a 20M limit costs about $0.013.
AUTO_MULT_CHAINS="4217" # Tempo
AUTO_MULT_VALUE=1200

# Verification: forge reads ETHERSCAN_API_KEY from the environment (or .env) itself;
# without it, forge verify-contract uses Sourcify.

usage() {
  cat <<'EOF'
Usage: script/deploy-route.sh --reporter-chain <rpc> --adapter-chain <rpc> [signer] [options] <bridges | mode>

Bridges (deploy, any of): --hashi --lz --vea --ccip --debridge --axelar --cctp
Modes (exactly one, no bridge flags): --set-dispatcher | --handover | --check-cctp
  --check-cctp reads the recorded CCTP pair on both chains: no signer flag, no forge, nothing sent
Signer (at most one; README, Signing):
  (none)                                DEPLOYER_KEY, a raw key in the shell or .env
  --account <name>                      keystore ~/.foundry/keystores/<name>; signs as DEPLOYER_ADDRESS
  --keystore <file>                     keystore file; signs as DEPLOYER_ADDRESS
  --password-file <file>                with --account or --keystore; without it each broadcast step prompts
  --unlocked                            anvil nodes only: the node sends as DEPLOYER_ADDRESS (dev account or
                                        impersonated); turns verification off
On an anvil node (any signer) every forge script call gets --no-storage-caching: a fork keeps the real chain id.
Options:
  --reporter-gas-multiplier <percent>   default 130, 1200 on repriced chains (Tempo)
  --adapter-gas-multiplier <percent>
  --reporter-priority-gas-price <wei>   tip of every broadcast on that side (decimal wei); default: forge's
  --adapter-priority-gas-price <wei>    estimate from the fee history, which a few high bidders can skew on a
                                        quiet chain, so that every transaction pays their tip
  --reporter-max-fee-per-gas <wei>      max fee of every broadcast on that side (decimal wei); default: forge's,
  --adapter-max-fee-per-gas <wei>       2 x base fee + its tip estimate. Each transaction needs gas limit x max
                                        fee up front; a tip given above a max fee set here is refused before any step
  --no-verify                           skip forge verify-contract (always off on 31337/1337)
REPORTER_CHAIN_ID and ADAPTER_CHAIN_ID come from the shell or .env and must match the RPCs.
Never pass a key, password or mnemonic as an argument: --private-key, --password, --mnemonic and -i are refused.
EOF
}

# ----------------------------
# Parse args
# ----------------------------
# The value of a value-taking option (a signer flag, an RPC or a gas multiplier): present, non-empty and not another
# option, so a refused flag that follows it is refused, never taken as its value and printed.
_signer_value() {
  local flag="$1" what="$2"
  shift 2
  if [[ $# -lt 1 || -z "$1" || "$1" == -* ]]; then
    echo "❌ $flag needs $what" >&2
    return 1
  fi
}
# A path as given, or under the caller's directory when relative.
_abs_path() { if [[ "$1" == /* ]]; then printf '%s' "$1"; else printf '%s/%s' "$CALLER_PWD" "$1"; fi; }

while [[ $# -gt 0 ]]; do
  case $1 in
    --account)
      _signer_value --account "a keystore name" "${@:2}" || exit 1
      ACCOUNT_NAME="$2" N_ACCOUNT=$((N_ACCOUNT + 1))
      shift 2
      ;;
    --keystore)
      _signer_value --keystore "a keystore file" "${@:2}" || exit 1
      KEYSTORE_PATH="$(_abs_path "$2")" N_KEYSTORE=$((N_KEYSTORE + 1))
      shift 2
      ;;
    --password-file)
      _signer_value --password-file "a file holding the keystore password" "${@:2}" || exit 1
      PASSWORD_FILE="$(_abs_path "$2")" N_PASSWORD_FILE=$((N_PASSWORD_FILE + 1))
      shift 2
      ;;
    --unlocked) N_UNLOCKED=$((N_UNLOCKED + 1)); shift ;;
    # Secrets never go on a command line (ps and shell history show it). Only the flag family is printed: the token
    # itself may carry a value glued on without "=".
    --private-key* | --password | --password=* | --mnemonic* | -i | --interactive*)
      case "$1" in
        --private-key*) family=--private-key ;;
        --password*) family=--password ;;
        --mnemonic*) family=--mnemonic ;;
        --interactive*) family=--interactive ;;
        *) family=-i ;;
      esac
      echo "❌ $family is refused: this script never takes a key, password or mnemonic as an argument. Sign with"
      echo "   --account or --keystore (and --password-file), or DEPLOYER_KEY in .env (README, Signing)"
      exit 1
      ;;
    --reporter-chain)
      _signer_value --reporter-chain "an RPC URL" "${@:2}" || exit 1
      REPORTER_CHAIN="$2"
      shift 2
      ;;
    --adapter-chain)
      _signer_value --adapter-chain "an RPC URL" "${@:2}" || exit 1
      ADAPTER_CHAIN="$2"
      shift 2
      ;;
    --reporter-gas-multiplier)
      _signer_value --reporter-gas-multiplier "a percent" "${@:2}" || exit 1
      REPORTER_GAS_MULT="$2"
      shift 2
      ;;
    --adapter-gas-multiplier)
      _signer_value --adapter-gas-multiplier "a percent" "${@:2}" || exit 1
      ADAPTER_GAS_MULT="$2"
      shift 2
      ;;
    --reporter-priority-gas-price)
      _signer_value --reporter-priority-gas-price "a tip in wei" "${@:2}" || exit 1
      REPORTER_PRIORITY_FEE="$2"
      shift 2
      ;;
    --adapter-priority-gas-price)
      _signer_value --adapter-priority-gas-price "a tip in wei" "${@:2}" || exit 1
      ADAPTER_PRIORITY_FEE="$2"
      shift 2
      ;;
    --reporter-max-fee-per-gas)
      _signer_value --reporter-max-fee-per-gas "a max fee in wei" "${@:2}" || exit 1
      REPORTER_MAX_FEE="$2"
      shift 2
      ;;
    --adapter-max-fee-per-gas)
      _signer_value --adapter-max-fee-per-gas "a max fee in wei" "${@:2}" || exit 1
      ADAPTER_MAX_FEE="$2"
      shift 2
      ;;
    --hashi) USE_HASHI=true; shift ;;
    --lz) USE_LZ=true; shift ;;
    --vea) USE_VEA=true; shift ;;
    --ccip) USE_CCIP=true; shift ;;
    --debridge) USE_DEBRIDGE=true; shift ;;
    --axelar) USE_AXELAR=true; shift ;;
    --cctp) USE_CCTP=true; shift ;;
    --set-dispatcher) MODE_SET_DISPATCHER=true; shift ;;
    --handover) MODE_HANDOVER=true; shift ;;
    --check-cctp) MODE_CHECK_CCTP=true; shift ;;
    --no-verify) NO_VERIFY=true; shift ;;
    --lightbulb)
      echo "❌ --lightbulb was removed: the Switch cannot dispatch through PR #529 reporters (it is not a VouchedDispatcher); script/lightbulb/*.s.sol remain for manual use"
      exit 1
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    # Nothing after a "=" is printed, and nothing of an argument that is not an option: either could be a secret.
    -*)
      if [[ "$1" == *=* ]]; then
        echo "❌ Unknown argument: ${1%%=*}=… (value not shown; pass a value as the next argument)"
      else
        echo "❌ Unknown argument: $1"
      fi
      usage
      exit 1
      ;;
    *)
      echo "❌ Unexpected argument (not shown): it is not an option, nor the value of the option before it"
      usage
      exit 1
      ;;
  esac
done

# ----------------------------
# Validation (no RPC calls yet)
# ----------------------------
if [[ -z "$REPORTER_CHAIN" || -z "$ADAPTER_CHAIN" ]]; then
  echo "❌ --reporter-chain and --adapter-chain are required"
  exit 1
fi

BRIDGES=()
$USE_HASHI && BRIDGES+=(hashi)
$USE_LZ && BRIDGES+=(lz)
$USE_VEA && BRIDGES+=(vea)
$USE_CCIP && BRIDGES+=(ccip)
$USE_DEBRIDGE && BRIDGES+=(debridge)
$USE_AXELAR && BRIDGES+=(axelar)
$USE_CCTP && BRIDGES+=(cctp)

MODES=0
$MODE_SET_DISPATCHER && MODES=$((MODES + 1))
$MODE_HANDOVER && MODES=$((MODES + 1))
$MODE_CHECK_CCTP && MODES=$((MODES + 1))

if ((MODES > 1)); then
  echo "❌ --set-dispatcher, --handover and --check-cctp are separate runs: pass one of them"
  exit 1
fi
if ((MODES == 1 && ${#BRIDGES[@]} > 0)); then
  echo "❌ a mode flag (--set-dispatcher / --handover / --check-cctp) cannot be combined with bridge flags"
  exit 1
fi
if ((MODES == 0 && ${#BRIDGES[@]} == 0)); then
  echo "❌ pass at least one bridge flag (--hashi / --lz / --vea / --ccip / --debridge / --axelar / --cctp) or one mode (--set-dispatcher / --handover / --check-cctp)"
  exit 1
fi

for v in "$REPORTER_GAS_MULT" "$ADAPTER_GAS_MULT"; do
  if [[ -n "$v" && ! "$v" =~ ^[1-9][0-9]*$ ]]; then
    # Shown only when it is digits: anything else could be a secret typed in the wrong place.
    if [[ "$v" =~ ^[0-9]+$ ]]; then shown="$v"; else shown="(value not shown)"; fi
    echo "❌ gas multiplier must be a positive integer (percent), got: $shown"
    exit 1
  fi
  if [[ -n "$v" ]] && ((v < 100)); then
    echo "⚠️  gas multiplier $v is below 100: forge will set gas limits under its own estimate"
  fi
done
# A tip or a max fee is decimal wei (no unit, no hex, at most 30 digits). The value is never printed: a secret typed in
# the wrong place would be. The digits are spelled out: in some UTF-8 locales [0-9] also matches non-ASCII digits.
for pair in "--reporter-priority-gas-price:$REPORTER_PRIORITY_FEE" "--adapter-priority-gas-price:$ADAPTER_PRIORITY_FEE" \
  "--reporter-max-fee-per-gas:$REPORTER_MAX_FEE" "--adapter-max-fee-per-gas:$ADAPTER_MAX_FEE"; do
  v="${pair#*:}"
  if [[ -n "$v" && ! "$v" =~ ^(0|[123456789][0123456789]{0,29})$ ]]; then
    echo "❌ ${pair%%:*} must be a decimal wei amount: digits only, no unit or 0x (value not shown)"
    exit 1
  fi
done
# Where forge sends EIP-1559 transactions it refuses a tip above the max fee, but only when that side's first step
# broadcasts, after the other side may have deployed and recorded contracts: a side given both is compared here,
# before anything runs, on every chain, for each side the mode broadcasts on (--check-cctp broadcasts on neither,
# --set-dispatcher on the reporter chain only). A bash integer holds 18 digits, so both are padded to 30 and compared
# in 15-digit halves (10#: a leading 0 is not octal).
_wei_above() {
  local a="000000000000000000000000000000$1" b="000000000000000000000000000000$2"
  a="${a: -30}" b="${b: -30}"
  ((10#${a:0:15} > 10#${b:0:15} || (10#${a:0:15} == 10#${b:0:15} && 10#${a:15} > 10#${b:15})))
}
for side in reporter adapter; do
  $MODE_CHECK_CCTP && continue
  [[ "$side" == adapter ]] && $MODE_SET_DISPATCHER && continue
  if [[ "$side" == reporter ]]; then
    tip="$REPORTER_PRIORITY_FEE" max_fee="$REPORTER_MAX_FEE"
  else
    tip="$ADAPTER_PRIORITY_FEE" max_fee="$ADAPTER_MAX_FEE"
  fi
  if [[ -n "$tip" && -n "$max_fee" ]] && _wei_above "$tip" "$max_fee"; then
    echo "❌ --$side-priority-gas-price is above --$side-max-fee-per-gas (values not shown): where forge sends EIP-1559"
    echo "   transactions it refuses such a pair, and only when that side's first step broadcasts. Nothing was run"
    exit 1
  fi
done

# ----------------------------
# Signer flags (no RPC yet). Only run_step's broadcasting forge call gets them (README, Signing).
# ----------------------------
for pair in "--account:$N_ACCOUNT" "--keystore:$N_KEYSTORE" "--unlocked:$N_UNLOCKED" "--password-file:$N_PASSWORD_FILE"; do
  if ((${pair##*:} > 1)); then
    echo "❌ ${pair%:*} is given ${pair##*:} times: pass it once"
    exit 1
  fi
done
if $MODE_CHECK_CCTP && ((N_ACCOUNT + N_KEYSTORE + N_UNLOCKED + N_PASSWORD_FILE > 0)); then
  echo "❌ --check-cctp only reads: pass no signer flag (--account, --keystore, --password-file, --unlocked)"
  exit 1
fi
if ((N_ACCOUNT + N_KEYSTORE + N_UNLOCKED > 1)); then
  given=()
  ((N_ACCOUNT == 0)) || given+=(--account)
  ((N_KEYSTORE == 0)) || given+=(--keystore)
  ((N_UNLOCKED == 0)) || given+=(--unlocked)
  echo "❌ pass one signer, not ${given[*]}: --account <name>, --keystore <file> or --unlocked (or none for DEPLOYER_KEY)"
  exit 1
fi
SIGNER_MODE=raw
((N_ACCOUNT == 0)) || SIGNER_MODE=account
((N_KEYSTORE == 0)) || SIGNER_MODE=keystore
((N_UNLOCKED == 0)) || SIGNER_MODE=unlocked
if ((N_PASSWORD_FILE == 1)); then
  if [[ "$SIGNER_MODE" != account && "$SIGNER_MODE" != keystore ]]; then
    echo "❌ --password-file goes with --account or --keystore only"
    exit 1
  fi
  # The argument is not printed: a password typed where the path belongs would be.
  if [[ ! -f "$PASSWORD_FILE" || ! -r "$PASSWORD_FILE" ]]; then
    echo "❌ the --password-file path (value not shown) is not a readable regular file"
    exit 1
  fi
fi
if [[ "$SIGNER_MODE" == keystore && (! -f "$KEYSTORE_PATH" || ! -r "$KEYSTORE_PATH") ]]; then
  echo "❌ the --keystore path (value not shown) is not a readable regular file (pass the keystore file, not its folder)"
  exit 1
fi

# The flags run_step passes to the broadcasting forge call.
SIGNER=()
case "$SIGNER_MODE" in
  account) SIGNER=(--account "$ACCOUNT_NAME") ;;
  keystore) SIGNER=(--keystore "$KEYSTORE_PATH") ;;
  unlocked) SIGNER=(--unlocked) ;;
esac
((N_PASSWORD_FILE == 0)) || SIGNER+=(--password-file "$PASSWORD_FILE")

# ----------------------------
# Ambient settings (no RPC yet)
# ----------------------------
# forge and cast read these from the shell and from .env as wallet, sender, chain, verifier, config or log settings
# (forge reads DAPP_* like FOUNDRY_*; cast wallet address reads TEMPO_*, forge script does not), so the account
# checked below and the signer could differ. Names only are printed, never values.
_ambient_name() {
  case "$1" in
    FOUNDRY_PROFILE) return 1 ;;
    ETH_* | FOUNDRY_* | DAPP_* | TEMPO_* | CHAIN | VERIFIER_URL | VERIFIER_API_KEY | RUST_LOG) return 0 ;;
    *) return 1 ;;
  esac
}
# .env is read here first, in one checked pass to its end (the last line too, with or without a final newline). forge
# stops loading .env at the first line it cannot parse, silently on forge 1.8.1, so every key below that line would be
# unset for forge (YAHO_ADDRESS, YARU_ADDRESS, DISPATCHER_ADDRESS, the bridge keys) while this script, which reads the
# file line by line, sees them. So every line, comments included, must hold only tabs and printable ASCII (forge stops
# at a byte that is not UTF-8), and be blank, a # comment, or one [export ]KEY=VALUE whose value is empty, one token
# without quotes, backslashes or $ (forge substitutes $NAME and fails on some forms), or one quoted string (no
# backslash inside: forge reads \' as an escaped quote; no $ between double quotes), optionally followed by
# " # comment". Anything else is refused by line number, and so is a file that ends in a space or tab with no final
# newline (forge drops that last key). awk prints only line numbers, key names and whether each DEPLOYER_KEY line is
# blank: no value reaches this script.
# shellcheck disable=SC2016 # an awk program: its $ is awk's field operator, not a shell expansion
_DOTENV_SCAN='{
  line = $0
  sub(/\r$/, "", line)
  if (line ~ /[^\t -~]/) { print "bad " NR; next }
  if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) next
  if (!match(line, /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_.]*[ \t]*=/)) { print "bad " NR; next }
  name = substr(line, 1, RLENGTH)
  rest = substr(line, RLENGTH + 1)
  sub(/^[ \t]+/, "", name)
  if (name ~ /^export[ \t]+[A-Za-z_]/) sub(/^export[ \t]+/, "", name)
  sub(/[ \t]*=$/, "", name)
  sub(/^[ \t]+/, "", rest)
  val = ""
  if (rest != "" && rest !~ /^#/) {
    c = substr(rest, 1, 1)
    if (c == "\"") ok = match(rest, /^"[^"\\$]*"/)
    else if (c == q) ok = match(rest, "^" q "[^" q "]*" q) && !index(substr(rest, 1, RLENGTH), "\\")
    else {
      match(rest, /^[^ \t]+/)
      val = substr(rest, 1, RLENGTH)
      ok = val !~ /[^!-~]/ && val !~ /["\\$]/ && !index(val, q)
    }
    if (!ok) { print "bad " NR; next }
    val = substr(rest, 1, RLENGTH)
    rest = substr(rest, RLENGTH + 1)
    if (rest !~ /^[ \t]*$/ && rest !~ /^[ \t]+#/) { print "bad " NR; next }
  }
  print "name " name
  if (name == "DEPLOYER_KEY") print "key " ((val == "" || val == "\"\"" || val == q q) ? 0 : 1)
}
END { print "last " NR }'
DOTENV_NAMES=()
DOTENV_KEY_LINES=0
DOTENV_KEY_NONBLANK=false
if [[ -e "$ROOT/.env" ]]; then
  if [[ ! -f "$ROOT/.env" || ! -r "$ROOT/.env" ]]; then
    echo "❌ .env is not a readable regular file"
    exit 1
  fi
  if ! scan="$(LC_ALL=C awk -v q="'" "$_DOTENV_SCAN" "$ROOT/.env")"; then
    echo "❌ .env could not be read to its end (awk failed): nothing was run"
    exit 1
  fi
  # The last byte only (awk cannot tell whether the last line has a newline).
  if ! last_byte="$(tail -c 1 "$ROOT/.env")"; then
    echo "❌ .env could not be read to its end (tail failed): nothing was run"
    exit 1
  fi
  bad=()
  last_line=0
  while IFS=' ' read -r kind item; do
    case "$kind" in
      bad) bad+=("$item") ;;
      name) DOTENV_NAMES+=("$item") ;;
      key)
        DOTENV_KEY_LINES=$((DOTENV_KEY_LINES + 1))
        [[ "$item" == 0 ]] || DOTENV_KEY_NONBLANK=true
        ;;
      last) last_line="$item" ;;
    esac
  done <<<"$scan"
  if ((${#bad[@]} > 0)); then
    if ((${#bad[@]} == 1)); then lines="line ${bad[*]}"; else lines="lines ${bad[*]}"; fi
    echo "❌ .env $lines: not blank, a # comment, or one [export ]KEY=VALUE line, or holds a byte that is not a tab or"
    echo "   printable ASCII (content not shown). The value must be empty, one token without spaces, quotes, backslashes"
    echo "   or \$, or one quoted string (no backslash inside, no \$ inside double quotes), optionally followed by"
    echo "   \" # comment\". forge stops loading .env at the first line it cannot parse (without a warning on forge"
    echo "   1.8.1), so every key below it would be unset for forge."
  fi
  if [[ "$last_byte" == " " || "$last_byte" == $'\t' ]]; then
    echo "❌ .env line $last_line, the last, ends in a space or tab with no final newline (content not shown): forge"
    echo "   then drops that line's key (without a warning on forge 1.8.1). Remove the trailing blank or end the file"
    echo "   with a newline."
    bad+=("$last_line")
  fi
  ((${#bad[@]} == 0)) || exit 1
fi

ambient=()
while IFS= read -r name; do
  if _ambient_name "$name"; then ambient+=("$name (shell)"); fi
done < <(compgen -e)
for name in ${DOTENV_NAMES[@]+"${DOTENV_NAMES[@]}"}; do
  if _ambient_name "$name"; then ambient+=("$name (.env)"); fi
done
if ((${#ambient[@]} > 0)); then
  echo "❌ unset these (values not shown): forge and cast read them as wallet, sender, chain, verifier, config or log"
  echo "   settings, so the signer could differ from the account this script checks. FOUNDRY_PROFILE is allowed."
  printf '     %s\n' "${ambient[@]}"
  exit 1
fi

# DEPLOYER_KEY is never read into a variable here: the .env pass above only tells whether each line sets it. Blank
# (also "" or '') counts as unset, as in the Solidity scripts.
_key_lines_in_env() { printf '%s' "$DOTENV_KEY_LINES"; }
_key_nonblank_in_env() { $DOTENV_KEY_NONBLANK; }
if [[ "$SIGNER_MODE" != raw ]]; then
  if [[ -n "${DEPLOYER_KEY:+x}" ]]; then
    echo "❌ DEPLOYER_KEY is set in the shell (value not shown): --$SIGNER_MODE signs without it. Unset it"
    exit 1
  fi
  if _key_nonblank_in_env; then
    echo "❌ .env sets DEPLOYER_KEY (value not shown): --$SIGNER_MODE signs without it. Leave it empty there"
    exit 1
  fi
fi

# ----------------------------
# Preflight
# ----------------------------
# --check-cctp never runs forge, so it does not need it.
TOOLS=(cast jq)
$MODE_CHECK_CCTP || TOOLS+=(forge)
for tool in "${TOOLS[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || { echo "❌ $tool not found on PATH"; exit 1; }
done

# The shell env if set, else the single KEY= (or KEY =) line of .env (export, quotes, CR and inline comments
# stripped), every form the line check above accepts and forge loads. .env is never sourced. A missing file or key
# gives an empty string. A key set twice, in either spelling, is refused: forge's dotenv keeps the first line, a
# sourced .env keeps the last.
_env_get() {
  local k="$1" n
  if [[ -n "${!k:-}" ]]; then
    printf '%s' "${!k}"
    return 0
  fi
  n="$(grep -cE "^[[:space:]]*(export[[:space:]]+)?${k}[[:space:]]*=" "$ROOT/.env" 2>/dev/null || true)"
  if ((${n:-0} > 1)); then
    echo "❌ $k is set $n times in .env: keep one line" >&2
    return 1
  fi
  { grep -E "^[[:space:]]*(export[[:space:]]+)?${k}[[:space:]]*=" "$ROOT/.env" 2>/dev/null || true; } |
    head -n 1 | cut -d= -f2- |
    sed -E 's/\r$//; s/^[[:space:]]+//; s/^#.*$//; s/[[:space:]]+#.*$//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'
}

REPORTER_CHAIN_ID="$(_env_get REPORTER_CHAIN_ID)" || exit 1
ADAPTER_CHAIN_ID="$(_env_get ADAPTER_CHAIN_ID)" || exit 1
for pair in "REPORTER_CHAIN_ID:$REPORTER_CHAIN_ID" "ADAPTER_CHAIN_ID:$ADAPTER_CHAIN_ID"; do
  key="${pair%%:*}" val="${pair#*:}"
  if [[ -z "$val" ]]; then
    echo "❌ set $key in .env or the shell"
    exit 1
  fi
  if [[ ! "$val" =~ ^[0-9]+$ ]]; then
    echo "❌ $key must be a chain id (digits), got: $val"
    exit 1
  fi
done
# forge loads .env without overriding the environment, so every forge call below uses the ids checked here.
export REPORTER_CHAIN_ID ADAPTER_CHAIN_ID

# The ids are looked up once; a failed lookup is fatal (no RPC, no route).
_chain_id_of() {
  local side="$1" rpc="$2" key="$3" expected="$4" id
  if ! id="$(cast chain-id --rpc-url "$rpc" 2>/dev/null)" || [[ ! "$id" =~ ^[0-9]+$ ]]; then
    # Shown only when it looks like an RPC URL: anything else could be a secret typed in the wrong place.
    if [[ "$rpc" =~ ^(https?|wss?):// ]]; then shown="$rpc"; else shown="value not shown"; fi
    echo "❌ cast chain-id failed on the $side RPC ($shown)" >&2
    return 1
  fi
  if [[ "$id" != "$expected" ]]; then
    echo "❌ the $side RPC is chain $id, but $key says $expected" >&2
    return 1
  fi
  printf '%s' "$id"
}
REPORTER_ID="$(_chain_id_of reporter "$REPORTER_CHAIN" REPORTER_CHAIN_ID "$REPORTER_CHAIN_ID")" || exit 1
ADAPTER_ID="$(_chain_id_of adapter "$ADAPTER_CHAIN" ADAPTER_CHAIN_ID "$ADAPTER_CHAIN_ID")" || exit 1
if [[ "$REPORTER_ID" == "$ADAPTER_ID" ]]; then
  echo "❌ the reporter and adapter chains are both $REPORTER_ID: a route needs two chains"
  exit 1
fi

# ----------------------------
# Signer pre-check: in every mode, before any forge call (README, Signing)
# ----------------------------
# Lower case without ${x,,}, which bash 3.2 (macOS) lacks.
_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
# DEPLOYER_ADDRESS is printed only once it is an address: a key pasted there by mistake is never echoed.
# --check-cctp signs nothing: it needs no signer and no DEPLOYER_ADDRESS.
DEPLOYER=""
$MODE_CHECK_CCTP || DEPLOYER="$(_env_get DEPLOYER_ADDRESS)" || exit 1
if [[ -n "$DEPLOYER" ]]; then
  if [[ ! "$DEPLOYER" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
    echo "❌ DEPLOYER_ADDRESS is not an address, 0x and 40 hex digits (value not shown)"
    exit 1
  fi
  if [[ "$DEPLOYER" =~ ^0x0{40}$ ]]; then
    echo "❌ DEPLOYER_ADDRESS is the zero address"
    exit 1
  fi
  # forge sees the address checked here: a blank shell value would otherwise hide the one in .env from forge.
  export DEPLOYER_ADDRESS="$DEPLOYER"
fi
if $MODE_CHECK_CCTP; then
  SIGNER_DESC="none (--check-cctp only reads)"
  DEPLOYER_DESC="none (--check-cctp only reads)"
elif [[ "$SIGNER_MODE" == raw ]]; then
  # forge reads a shell value before .env, and a blank one in the shell hides the key in .env.
  if [[ -n "${DEPLOYER_KEY+x}" ]]; then
    if [[ -z "${DEPLOYER_KEY:+x}" ]]; then
      echo "❌ DEPLOYER_KEY is blank in the shell, which hides any key in .env from forge: unset it, or sign with"
      echo "   --account or --keystore (README, Signing)"
      exit 1
    fi
    SIGNER_DESC="DEPLOYER_KEY, a raw key (from the shell)"
  else
    n="$(_key_lines_in_env)"
    if ((n > 1)); then
      echo "❌ DEPLOYER_KEY is set $n times in .env: keep one line"
      exit 1
    fi
    if ! _key_nonblank_in_env; then
      echo "❌ no signer: set DEPLOYER_KEY in .env or the shell (a raw key), or set DEPLOYER_ADDRESS and pass"
      echo "   --account <name> or --keystore <file> (README, Signing)"
      exit 1
    fi
    SIGNER_DESC="DEPLOYER_KEY, a raw key (from .env)"
  fi
  if [[ -n "$DEPLOYER" ]]; then
    DEPLOYER_DESC="$DEPLOYER (DEPLOYER_ADDRESS; forge refuses it unless it is DEPLOYER_KEY's address)"
  else
    DEPLOYER_DESC="DEPLOYER_KEY's address (set DEPLOYER_ADDRESS to have it shown and checked here)"
  fi
else
  if [[ -z "$DEPLOYER" ]]; then
    echo "❌ --$SIGNER_MODE signs as DEPLOYER_ADDRESS: set it in .env or the shell"
    exit 1
  fi
  # A blank shell value hides .env's DEPLOYER_KEY from forge, so the raw-key branch of the scripts cannot run.
  export DEPLOYER_KEY=
  case "$SIGNER_MODE" in
    account | keystore)
      if [[ "$SIGNER_MODE" == account ]]; then
        SIGNER_DESC="keystore account $ACCOUNT_NAME (~/.foundry/keystores)"
      else
        SIGNER_DESC="keystore file $KEYSTORE_PATH"
      fi
      if ((N_PASSWORD_FILE == 1)); then
        SIGNER_DESC="$SIGNER_DESC, password file $PASSWORD_FILE"
      else
        SIGNER_DESC="$SIGNER_DESC, password prompted here and at each broadcasting step"
      fi
      # The keystore must hold DEPLOYER_ADDRESS: forge would refuse only after a step's body wrote the route file.
      if ! signer="$(cast wallet address "${SIGNER[@]}")"; then
        echo "❌ cast wallet address could not open the keystore (error above): nothing was sent"
        exit 1
      fi
      if [[ "$(_lower "$signer")" != "$(_lower "$DEPLOYER")" ]]; then
        echo "❌ the keystore signs as $signer, but DEPLOYER_ADDRESS is $DEPLOYER: nothing was sent"
        exit 1
      fi
      DEPLOYER_DESC="$DEPLOYER (DEPLOYER_ADDRESS, the keystore's address)"
      ;;
    unlocked)
      for side in reporter adapter; do
        if [[ "$side" == reporter ]]; then rpc="$REPORTER_CHAIN"; else rpc="$ADAPTER_CHAIN"; fi
        if ! cast rpc --rpc-url "$rpc" anvil_nodeInfo >/dev/null 2>&1; then
          echo "❌ --unlocked is for anvil nodes only: the $side RPC ($rpc) does not answer anvil_nodeInfo"
          exit 1
        fi
      done
      SIGNER_DESC="--unlocked: both anvil nodes send as DEPLOYER_ADDRESS (a dev account, or impersonate it first)"
      DEPLOYER_DESC="$DEPLOYER (DEPLOYER_ADDRESS)"
      ;;
  esac
fi

# A local anvil fork keeps the real chain id, and forge would serve it state cached for that chain id (after
# anvil_setBalance forge still read the old balance). So every forge script call (simulation and broadcast) on an RPC
# that answers anvil_nodeInfo gets --no-storage-caching, in every signing mode. --unlocked checked both RPCs above;
# in the other modes the probe is not fatal (a public RPC refuses the method).
NO_CACHE_REPORTER=false
NO_CACHE_ADAPTER=false
if [[ "$SIGNER_MODE" == unlocked ]]; then
  NO_CACHE_REPORTER=true
  NO_CACHE_ADAPTER=true
elif ! $MODE_CHECK_CCTP; then
  if cast rpc --rpc-url "$REPORTER_CHAIN" anvil_nodeInfo >/dev/null 2>&1; then NO_CACHE_REPORTER=true; fi
  if cast rpc --rpc-url "$ADAPTER_CHAIN" anvil_nodeInfo >/dev/null 2>&1; then NO_CACHE_ADAPTER=true; fi
fi
_no_cache() { if [[ "$1" == reporter ]]; then $NO_CACHE_REPORTER; else $NO_CACHE_ADAPTER; fi; }
for side in reporter adapter; do
  if _no_cache "$side"; then echo "ℹ️  $side chain: an anvil node, every forge script call gets --no-storage-caching"; fi
done

# Verification per side: off with --no-verify, with --unlocked, and on local chains (nothing to verify against).
_verify_on() {
  local side="$1" id="$2"
  if $NO_VERIFY; then
    echo "ℹ️  $side chain: verification off (--no-verify)" >&2
    echo false
  elif [[ "$SIGNER_MODE" == unlocked ]]; then
    # A fork keeps the real chain id: verifying would upload sources for contracts that exist only locally.
    echo "ℹ️  $side chain: verification off (--unlocked, a local anvil node)" >&2
    echo false
  elif [[ "$id" == "31337" || "$id" == "1337" ]]; then
    echo "ℹ️  $side chain: verification off (local chain $id)" >&2
    echo false
  else
    echo true
  fi
}
REPORTER_VERIFY="$(_verify_on reporter "$REPORTER_ID")"
ADAPTER_VERIFY="$(_verify_on adapter "$ADAPTER_ID")"

# The route file the Solidity scripts read and write (DeploymentState._statePath).
ROUTE_FILE="broadcast/${REPORTER_ID}-${ADAPTER_ID}.json"
if [[ -f "$ROUTE_FILE" ]]; then
  if ! version="$(jq -r '.stateVersion // empty' "$ROUTE_FILE" 2>/dev/null)"; then
    echo "❌ $ROUTE_FILE is not valid JSON: repair it or archive it outside broadcast/"
    exit 1
  fi
  if [[ -z "$version" ]]; then
    echo "❌ $ROUTE_FILE has no stateVersion: it is a pre-#529 route file. Archive it outside broadcast/ before"
    echo "   deploying this pair again (--set-dispatcher and --handover do not act on pre-#529 routes)"
    exit 1
  fi
  if [[ "$version" != "2" ]]; then
    echo "❌ $ROUTE_FILE has stateVersion $version; this script expects 2"
    exit 1
  fi
elif ((MODES == 1)); then
  echo "❌ $ROUTE_FILE does not exist: deploy the route first (no contracts to act on)"
  exit 1
fi

# Gas multiplier: auto-raised on chains known to reprice execution, unless set explicitly.
_auto_mult_for() {
  local id="$1" c
  for c in $AUTO_MULT_CHAINS; do
    if [[ "$id" == "$c" ]]; then
      echo "$AUTO_MULT_VALUE"
      return
    fi
  done
}
if [[ -z "$REPORTER_GAS_MULT" ]]; then
  REPORTER_GAS_MULT="$(_auto_mult_for "$REPORTER_ID")"
  [[ -n "$REPORTER_GAS_MULT" ]] && echo "ℹ️  reporter chain needs repriced gas; using --gas-estimate-multiplier $REPORTER_GAS_MULT"
fi
if [[ -z "$ADAPTER_GAS_MULT" ]]; then
  ADAPTER_GAS_MULT="$(_auto_mult_for "$ADAPTER_ID")"
  [[ -n "$ADAPTER_GAS_MULT" ]] && echo "ℹ️  adapter chain needs repriced gas; using --gas-estimate-multiplier $ADAPTER_GAS_MULT"
fi
REPORTER_GAS_FLAG=()
ADAPTER_GAS_FLAG=()
[[ -n "$REPORTER_GAS_MULT" ]] && REPORTER_GAS_FLAG=(--gas-estimate-multiplier "$REPORTER_GAS_MULT")
[[ -n "$ADAPTER_GAS_MULT" ]] && ADAPTER_GAS_FLAG=(--gas-estimate-multiplier "$ADAPTER_GAS_MULT")
# The tip rides in the same per-side arrays: only run_step's broadcasting forge call uses them.
[[ -n "$REPORTER_PRIORITY_FEE" ]] && REPORTER_GAS_FLAG+=(--priority-gas-price "$REPORTER_PRIORITY_FEE")
[[ -n "$ADAPTER_PRIORITY_FEE" ]] && ADAPTER_GAS_FLAG+=(--priority-gas-price "$ADAPTER_PRIORITY_FEE")
# So does the max fee (forge: --with-gas-price is maxFeePerGas on EIP-1559 chains).
[[ -n "$REPORTER_MAX_FEE" ]] && REPORTER_GAS_FLAG+=(--with-gas-price "$REPORTER_MAX_FEE")
[[ -n "$ADAPTER_MAX_FEE" ]] && ADAPTER_GAS_FLAG+=(--with-gas-price "$ADAPTER_MAX_FEE")

echo "🚀 Chain pair ${REPORTER_ID} -> ${ADAPTER_ID} (route file $ROUTE_FILE)"
echo "  Reporter chain: $REPORTER_CHAIN"
echo "  Adapter chain:  $ADAPTER_CHAIN"
echo "  Reporter gas multiplier: ${REPORTER_GAS_MULT:-default(130)}"
echo "  Adapter gas multiplier:  ${ADAPTER_GAS_MULT:-default(130)}"
echo "  Reporter priority fee: ${REPORTER_PRIORITY_FEE:-estimated by forge}${REPORTER_PRIORITY_FEE:+ wei}"
echo "  Adapter priority fee:  ${ADAPTER_PRIORITY_FEE:-estimated by forge}${ADAPTER_PRIORITY_FEE:+ wei}"
echo "  Reporter max fee: ${REPORTER_MAX_FEE:-set by forge (2 x base fee + its tip estimate)}${REPORTER_MAX_FEE:+ wei}"
echo "  Adapter max fee:  ${ADAPTER_MAX_FEE:-set by forge (2 x base fee + its tip estimate)}${ADAPTER_MAX_FEE:+ wei}"
echo "  Signer:   $SIGNER_DESC"
echo "  Deployer: $DEPLOYER_DESC"

# ----------------------------
# Helpers
# ----------------------------
_rpc() { if [[ "$1" == reporter ]]; then echo "$REPORTER_CHAIN"; else echo "$ADAPTER_CHAIN"; fi; }
_id() { if [[ "$1" == reporter ]]; then echo "$REPORTER_ID"; else echo "$ADAPTER_ID"; fi; }

# A forge script call that never broadcasts (preflight, simulation, check()). Exits 1 when it fails.
simulate() {
  local side="$1" target="$2" what="$3" extra=()
  shift 3
  echo "🔎 $what ($side chain)"
  if _no_cache "$side"; then extra=(--no-storage-caching); fi
  # No signer flags: a simulation needs none, and forge would open a --password-file even here.
  if ! forge script "$target" --via-ir --rpc-url "$(_rpc "$side")" ${extra[@]+"${extra[@]}"} ${1+"$@"}; then
    echo "❌ $what failed on the $side chain: nothing was broadcast by this call"
    exit 1
  fi
}

# Contracts this run created, as "key address" lines, verified at the end.
NEW_KEYS=()
STEP_BACKUP=""
STEP_HAD_FILE=false
STEP_NAME=""
STEP_RUN_FILE=""
STEP_RUN_SIG=""
STEP_NONCE=""
INTERRUPTED=false
STEP_FORGE_OK=false
VERIFYING=false
CHECKING_CCTP=false

_cleanup_backup() {
  [[ -n "$STEP_BACKUP" ]] && rm -f "$STEP_BACKUP"
  STEP_BACKUP=""
}

# An exit in the middle of a step whose forge did not finish (a signal bash does not trap) restores the route file
# before the backup is removed.
_on_exit() {
  if [[ -n "$STEP_NAME" ]] && ! $STEP_FORGE_OK; then _restore_route_file; fi
  _cleanup_backup
}
trap _on_exit EXIT

# A file's checksum, or "none" when it does not exist: tells whether forge rewrote run-latest.json during a step.
_file_sig() { if [[ -f "$1" ]]; then cksum <"$1"; else echo none; fi; }
_run_file_written() { [[ "$(_file_sig "$STEP_RUN_FILE")" != "$STEP_RUN_SIG" ]]; }
# A count jq reads from the step's run-latest.json, 0 when it cannot be read.
_run_count() {
  local n
  n="$(jq "$1" "$STEP_RUN_FILE" 2>/dev/null)" || n=0
  if [[ "$n" =~ ^[0-9]+$ ]]; then printf '%s' "$n"; else printf 0; fi
}

# A jq function: a run-latest.json transaction's nonce in decimal, as cast nonce prints it (forge writes it in hex),
# or "?" when it cannot be read. It uses no regex: some jq builds have none.
_JQ_NONCE='def nonce: (.transaction.nonce? // null)
  | if type == "number" then .
    elif type == "string" and startswith("0x") and length > 2
      and (.[2:] | ascii_downcase | explode | all(.[]; (. >= 48 and . <= 57) or (. >= 97 and . <= 102)))
    then .[2:] | ascii_downcase | explode | reduce .[] as $c (0; . * 16 + $c - (if $c >= 97 then 87 else 48 end))
    else "?" end;'

# The deployer's nonce on a side ("latest" or "pending"), empty when unknown (no DEPLOYER_ADDRESS in raw mode, or the
# RPC failed). Only read, never needed: a failed read never stops a step.
_deployer_nonce() {
  local n
  [[ -n "$DEPLOYER" ]] || return 0
  n="$(cast nonce --block "$2" --rpc-url "$(_rpc "$1")" "$DEPLOYER" 2>/dev/null)" || return 0
  [[ "$n" =~ ^[0-9]+$ ]] && printf '%s' "$n"
  return 0
}

# Prints the deployer's nonces around the failed step and the address a CREATE at each new nonce would have. Returns
# 0 only when both nonces are known and equal to the nonce before the step (no transaction from the deployer).
_nonce_report() {
  local side="$1" latest pending n last addr
  if [[ -z "$DEPLOYER" ]]; then
    echo "   The deployer's address is unknown here (raw key without DEPLOYER_ADDRESS): read its nonce on the $side chain"
    echo "   now (cast nonce --block pending and --block latest) and compare it with its nonce before this step; a"
    echo "   CREATE at nonce N is at cast compute-address --nonce N <deployer>: look for code there (cast code)."
    return 1
  fi
  latest="$(_deployer_nonce "$side" latest)"
  pending="$(_deployer_nonce "$side" pending)"
  echo "   Deployer $DEPLOYER nonce on the $side chain: ${STEP_NONCE:-unknown} before this step, now ${latest:-unknown} (latest)"
  echo "   and ${pending:-unknown} (pending)."
  if [[ -z "$STEP_NONCE" || -z "$latest" || -z "$pending" ]]; then
    echo "   A figure is unknown (the RPC did not answer): read them again with cast nonce --block latest / pending."
    return 1
  fi
  last=$((pending > latest ? pending : latest))
  ((last > STEP_NONCE)) || last=$((STEP_NONCE + 1))
  for ((n = STEP_NONCE; n < last && n < STEP_NONCE + 5; n++)); do
    addr="$(cast compute-address --nonce "$n" "$DEPLOYER" 2>/dev/null | awk '{print $NF}')" || addr=""
    echo "   A CREATE at nonce $n is at ${addr:-?}: cast code ${addr:-<address>} --rpc-url <the $side chain RPC>"
  done
  [[ "$latest" == "$STEP_NONCE" && "$pending" == "$STEP_NONCE" ]]
}

# The route-file key a CCTP step records, empty for other steps.
_cctp_step_key() {
  case "$1" in
    *DeployCCTPReporter*) echo cctpReporter ;;
    *DeployCCTPAdapter*) echo cctpAdapter ;;
    *) echo "" ;;
  esac
}

# Puts the route file back as it was before the failed step (or removes it if the step created it).
_restore_route_file() {
  [[ -n "$STEP_NAME" ]] || return 0
  if $STEP_HAD_FILE; then
    cp "$STEP_BACKUP" "$ROUTE_FILE"
  else
    rm -f "$ROUTE_FILE"
  fi
}

_step_failed() {
  local side="$1" target="$2" total=0 sent=0 mined=0 created=0 evidence="" still=false key mined_create written="" form
  # A step that created the route file loses it to the restore: what it wrote is kept for the adoption text below.
  if ! $STEP_HAD_FILE; then written="$(jq -c . "$ROUTE_FILE" 2>/dev/null)" || written=""; fi
  _restore_route_file
  if $INTERRUPTED; then
    echo "❌ interrupted during $target on the $side chain (forge exited with an error)"
  else
    echo "❌ step failed: $target on the $side chain"
  fi
  # forge writes run-latest.json with every planned transaction before it sends one: a hash means sent. The file is
  # evidence only when this step wrote it and it can be read whole.
  if ! _run_file_written; then
    evidence="forge did not write $STEP_RUN_FILE in this step (it failed before broadcasting, or before saving)"
  elif ! jq -e '(.transactions | type == "array") and (.receipts | type == "array")' "$STEP_RUN_FILE" >/dev/null 2>&1; then
    evidence="$STEP_RUN_FILE was written in this step but cannot be read whole"
  else
    total="$(_run_count '.transactions | length')"
    sent="$(_run_count '[.transactions[] | select(.hash != null)] | length')"
    mined="$(_run_count '.receipts | length')"
    created="$(_run_count '[.transactions[] | select(.hash != null and ((.transactionType // "") | startswith("CREATE")))] | length')"
  fi
  echo "   $ROUTE_FILE restored to its state before this step."
  if ((sent == 0)); then
    # "Nothing was sent" needs both: a run file that lists no sent transaction, and nonces that did not move.
    if _nonce_report "$side"; then still=true; fi
    if [[ -z "$evidence" ]] && $still; then
      echo "   Nothing was sent by this step ($STEP_RUN_FILE lists no sent transaction and the nonces did not move): fix"
      echo "   the error above, then continue from this step (README, Recovery)."
    else
      echo "   ⚠️  Submission status UNKNOWN: ${evidence:-$STEP_RUN_FILE lists no sent transaction, but the nonces above moved or are unknown}."
      echo "   Before any retry, compare the deployer's latest and pending nonce on the $side chain with its nonce before"
      echo "   this step, and look for code at the CREATE address of each new nonce (figures above). Retry only when"
      echo "   neither shows a transaction of this step; else finish from what was mined (README, Recovery)."
    fi
  else
    echo "   $sent of $total transactions were sent; the run file has a receipt for $mined of them; restoring the route file does not undo them."
    if ((mined > 0)); then
      echo "   $STEP_RUN_FILE: .receipts lists the receipts forge recorded (a .transactions entry with hash null was never sent):"
      jq -r '.receipts[]? | "     \(.status) \(.transactionHash) " + (if .contractAddress
          then "created \(.contractAddress)" else "to \(.to // "-")" end)' "$STEP_RUN_FILE" 2>/dev/null || true
    else
      echo "   No receipt recorded yet ($STEP_RUN_FILE)."
    fi
    if ((sent > mined)); then
      # forge 1.8.1 records no receipt for a transaction that was mined and reverted: it is listed here too.
      echo "   Sent without a receipt in the run file (not mined yet, or mined, whether it succeeded or reverted):"
      jq -r "$_JQ_NONCE"'[.receipts[]?.transactionHash] as $m | .transactions[]
        | select(.hash != null) | select(.hash as $h | $m | index($h) | not)
        | "     sent \(.hash) nonce \(nonce) \(.transactionType) " + (if .transactionType == "CALL"
            then (if (.transaction.input // .transaction.data // "0x") == "0x"
              then "value transfer \(.transaction.value // "?") wei (hex)"
              else (.function // "call \((.transaction.input // .transaction.data // "")[0:10])") end)
              + " to \(.contractAddress // "-")"
            else "\(.contractAddress // "-")" end)' "$STEP_RUN_FILE" 2>/dev/null || true
      echo "   Before rerunning this step, check each with cast tx <hash> blockNumber --rpc-url <the $side chain RPC>."
      echo "   A block number means mined: then cast receipt <hash> status --rpc-url <the $side chain RPC> prints true"
      echo "   if it succeeded, false if it reverted. Empty (pending) or 'not found' (this node does not know it; another"
      echo "   node may) is UNKNOWN: it can still be mined, and sending it again at a new nonce could run it twice."
      echo "   Its nonce N is settled once the deployer's nonce is above N: it was mined, or another transaction took N."
      echo "   Read the nonce with cast nonce --block latest ${DEPLOYER:-<deployer>} --rpc-url <the $side chain RPC>"
      echo "   (--block finalized on a chain that reorgs). If it stays UNKNOWN (no node mines it, or its fee is too low),"
      echo "   settle N yourself: send a transaction at --nonce N with a higher fee than the original and a max fee above"
      echo "   the current base fee (cast base-fee). A node that knows the original prints its fees: cast tx <hash>"
      echo "   maxFeePerGas and maxPriorityFeePerGas (in hex), or gasPrice for a legacy one. A node that still holds the"
      echo "   original refuses an equal or lower fee. Use the call's cast send line below, if listed, with --gas-price"
      echo "   (max fee) and --priority-gas-price (tip) added; while this node holds the original, add its --gas-limit"
      echo "   too (cast tx <hash> gas). Or send a 0-value transfer (signer flags as in README, Signing):"
      echo "   cast send ${DEPLOYER:-<deployer>} --value 0 --nonce N --gas-price <wei> --priority-gas-price <wei> --rpc-url <the $side chain RPC>"
    fi
    key="$(_cctp_step_key "$target")"
    mined_create=""
    if [[ -n "$key" ]]; then
      mined_create="$(jq -r 'first(.receipts[]? | select((.status == "0x1" or .status == 1) and .contractAddress != null)
        | .contractAddress) // empty' "$STEP_RUN_FILE" 2>/dev/null)" || mined_create=""
    fi
    if [[ -n "$mined_create" ]]; then
      # A second CREATE would leave this one configured but unrecorded: adopt it instead.
      echo "   The $key CREATE was mined: $mined_create, not in $ROUTE_FILE. Adopt it instead of deploying a second one:"
      echo "     1. check it has code: cast code $mined_create --rpc-url <the $side chain RPC>"
      if $STEP_HAD_FILE; then
        echo "     2. record it: jq '.$key = \"$mined_create\"' $ROUTE_FILE > $ROUTE_FILE.new && mv $ROUTE_FILE.new $ROUTE_FILE"
      else
        # The file as the step wrote it, with the mined address; a placeholder for the Yaho if it cannot be read.
        form="$(jq -c --arg k "$key" --arg a "$mined_create" '.[$k] = $a' <<<"$written" 2>/dev/null)" || form=""
        if [[ -z "$form" || "$form" == *"'"* ]]; then
          form="{\"stateVersion\":\"2\",\"yaho\":\"<the route's Yaho>\",\"$key\":\"$mined_create\"}"
        fi
        echo "     2. record it: this step created $ROUTE_FILE and the restore removed it, so create it again:"
        echo "        jq -n '$form' > $ROUTE_FILE"
      fi
      echo "     3. send as the deployer only the calls of this step that did not take effect (signer flags as in README,"
      echo "        Signing; never this step's forge command). Skip a call sent as <hash> if cast tx shows a block number"
      echo "        for it and cast receipt <hash> status --rpc-url <the $side chain RPC> prints true. A line with --nonce N"
      echo "        reuses the nonce of that send, so only one of the two can be mined. The node refuses it as underpriced"
      echo "        while it holds the original and the fee is not higher, and with nonce too low once N is settled; without"
      echo "        --gas-limit, cast refuses it when the call would revert (gas estimation fails). Once N is settled, send"
      echo "        it without --nonce only if it reverted (false; fix the cause first) or the pair check (4) reports its"
      echo "        value missing. Send a (never sent) line only once the nonce of every sent transaction above is settled:"
      echo "        cast takes the latest nonce, so a line without --nonce sent while one is pending takes that one's nonce:"
      jq -r "$_JQ_NONCE"'[.receipts[]? | select(.status == "0x1" or .status == 1) | .transactionHash] as $m | .transactions[]
        | select(.transactionType == "CALL") | select(.hash == null or (.hash as $h | $m | index($h) | not))
        | "          cast send \(.contractAddress // .transaction.to) \"\(.function // "?")\" \((.arguments // []) | join(" "))"
          + (if .hash == null then " --rpc-url <RPC>   (never sent)"
            else " --nonce \(nonce | if . == "?" then "<its nonce>" else . end) --rpc-url <RPC>   (sent as \(.hash))" end)' \
        "$STEP_RUN_FILE" 2>/dev/null || true
      if [[ "$key" == cctpReporter ]]; then
        echo "     4. run the CCTP adapter step (README, per-step commands), then check the pair: $(_check_cctp_cmd)"
      else
        echo "     4. check the pair: $(_check_cctp_cmd)"
      fi
    elif [[ -n "$key" ]] && ((created > 0)); then
      echo "   The $key CREATE was sent but has no successful receipt yet. Once its nonce is settled (above), look for"
      echo "   code at its address (listed above) with cast code. No code means it deployed nothing (it reverted, or"
      echo "   another transaction took its nonce): rerun this step once the cause is fixed (often a gas multiplier set"
      echo "   too low). Code means it was mined: adopt it (README, Recovery) instead of deploying a second one, then"
      if [[ "$key" == cctpReporter ]]; then
        echo "   run the CCTP adapter step (README, per-step commands): the pair check needs both contracts recorded."
        echo "   Then send the calls the pair check reports missing: $(_check_cctp_cmd)"
      else
        echo "   send the calls the pair check reports missing: $(_check_cctp_cmd)"
      fi
    elif ((created > 0)); then
      if ((sent > mined)); then
        echo "   A contract this step sent is not in the route file. Once each transaction without a receipt is settled"
        echo "   (above), finish the remaining steps with forge script (README)."
      else
        echo "   A contract mined here is not in the route file. Finish the remaining steps with forge script (README)."
      fi
    else
      echo "   This step deploys no contract: once each of its transactions without a receipt is settled (above), rerun it."
    fi
    if ((created > 0)); then
      echo "   Do not add --resume as forge suggests: it re-runs the script at a later nonce and records wrong addresses in $ROUTE_FILE (README, Recovery)."
    fi
  fi
  STEP_NAME=""
  print_unverified
  if $INTERRUPTED; then exit 130; fi
  exit 1
}

# INT, TERM and HUP: a closed terminal or a dropped SSH session counts as an interruption. Bash runs this only after
# the foreground forge has exited. During a step it only notes the signal: run_step then restores the route file if
# forge failed, or keeps it if forge finished the step.
_on_signal() {
  INTERRUPTED=true
  if [[ -n "$STEP_NAME" ]]; then
    return 0
  fi
  if $CHECKING_CCTP; then
    echo "❌ interrupted during the CCTP pair check: the pair is NOT CHECKED. Both contracts are recorded in $ROUTE_FILE;"
    echo "   check them (no signer, nothing sent) with: $(_check_cctp_cmd)"
    print_unverified
    exit 130
  fi
  if $VERIFYING; then
    echo "❌ interrupted during verification: the route is deployed; verify the rest with forge verify-contract"
  else
    echo "❌ interrupted"
    print_unverified
  fi
  exit 130
}
trap _on_signal INT TERM HUP

# Adds to NEW_KEYS each key this step added or changed whose address the step created (CREATE in run-latest.json).
# A key that records an existing contract (YAHO_ADDRESS, YARU_ADDRESS reuse) is not ours to verify.
_record_created() {
  [[ -f "$ROUTE_FILE" ]] || return 0
  _run_file_written || return 0
  local created line addr
  created="$(jq -r '.transactions[]? | ((select(.transactionType == "CREATE" or .transactionType == "CREATE2")
      | .contractAddress), (.additionalContracts[]?.address)) | select(. != null) | ascii_downcase' \
    "$STEP_RUN_FILE" 2>/dev/null || true)"
  [[ -n "$created" ]] || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    addr="$(printf '%s' "${line#* }" | tr '[:upper:]' '[:lower:]')"
    if grep -qxF -- "$addr" <<<"$created"; then
      NEW_KEYS+=("$line")
    fi
  done < <(jq -r --slurpfile o "$STEP_BACKUP" \
    'to_entries[] | select(.key != "stateVersion") | select($o[0][.key] != .value) | "\(.key) \(.value)"' \
    "$ROUTE_FILE")
}

# Broadcasts one step. The script body writes the route file before forge sends its transactions, so a failed step
# restores the file from a backup kept outside broadcast/.
run_step() {
  local side="$1" target="$2" gas=() extra=() rc=0
  # The ${a[@]+...} form keeps an empty array safe under set -u on bash 3.2 (macOS).
  if [[ "$side" == reporter ]]; then
    gas=(${REPORTER_GAS_FLAG[@]+"${REPORTER_GAS_FLAG[@]}"})
  else
    gas=(${ADAPTER_GAS_FLAG[@]+"${ADAPTER_GAS_FLAG[@]}"})
  fi
  if _no_cache "$side"; then extra=(--no-storage-caching); fi

  STEP_BACKUP="$(mktemp "${TMPDIR:-/tmp}/deploy-route.XXXXXX")"
  if [[ -f "$ROUTE_FILE" ]]; then
    STEP_HAD_FILE=true
    cp "$ROUTE_FILE" "$STEP_BACKUP"
  else
    STEP_HAD_FILE=false
    echo '{}' >"$STEP_BACKUP"
  fi
  STEP_RUN_FILE="broadcast/$(basename "${target%%:*}")/$(_id "$side")/run-latest.json"
  STEP_RUN_SIG="$(_file_sig "$STEP_RUN_FILE")"
  # Only for the failure report: what the deployer had sent before this step.
  STEP_NONCE="$(_deployer_nonce "$side" pending)"
  STEP_NAME="$target"
  STEP_FORGE_OK=false
  if $INTERRUPTED; then
    STEP_NAME=""
    echo "❌ interrupted before $target started"
    print_unverified
    exit 130
  fi

  # The only forge call that gets the signer flags.
  forge script "$target" --via-ir --rpc-url "$(_rpc "$side")" ${gas[@]+"${gas[@]}"} \
    ${extra[@]+"${extra[@]}"} ${SIGNER[@]+"${SIGNER[@]}"} --broadcast --slow || rc=$?
  if ((rc != 0)); then
    _step_failed "$side" "$target"
  fi
  STEP_FORGE_OK=true

  _record_created
  STEP_NAME=""
  _cleanup_backup
  if $INTERRUPTED; then
    echo "❌ interrupted after $target completed on the $side chain: $ROUTE_FILE keeps its result"
    echo "   Finish the remaining steps with forge script (README)."
    if [[ "$target" == *DeployCCTP* ]]; then
      echo "   The CCTP pair is not checked yet: once both CCTP steps are done, run $(_check_cctp_cmd)"
    fi
    print_unverified
    exit 130
  fi
}
# The chain a state key lives on, and the source of its contract.
_side_for_key() {
  case "$1" in
    yaho | *Reporter) echo reporter ;;
    hashi | yaru | *Adapter) echo adapter ;;
    *) echo "" ;;
  esac
}
_contract_for_key() {
  case "$1" in
    yaho) echo lib/hashi/packages/evm/contracts/Yaho.sol:Yaho ;;
    hashi) echo lib/hashi/packages/evm/contracts/Hashi.sol:Hashi ;;
    yaru) echo lib/hashi/packages/evm/contracts/Yaru.sol:Yaru ;;
    ccipReporter) echo src/adapters/chainlink/CCIPReporter.sol:CCIPReporter ;;
    ccipAdapter) echo src/adapters/chainlink/CCIPAdapter.sol:CCIPAdapter ;;
    deBridgeReporter) echo src/adapters/deBridge/DeBridgeReporter.sol:DeBridgeReporter ;;
    deBridgeAdapter) echo src/adapters/deBridge/DeBridgeAdapter.sol:DeBridgeAdapter ;;
    axelarReporter) echo src/adapters/axelar/AxelarReporter.sol:AxelarReporter ;;
    axelarAdapter) echo src/adapters/axelar/AxelarAdapter.sol:AxelarAdapter ;;
    veaReporter) echo src/adapters/vea/VeaReporter.sol:VeaReporter ;;
    veaAdapter) echo src/adapters/vea/VeaAdapter.sol:VeaAdapter ;;
    lzReporter) echo src/adapters/layerZero/LayerZeroReporter.sol:LayerZeroReporter ;;
    lzAdapter) echo src/adapters/layerZero/LayerZeroAdapter.sol:LayerZeroAdapter ;;
    cctpReporter) echo src/adapters/cctp/CCTPReporter.sol:CCTPReporter ;;
    cctpAdapter) echo src/adapters/cctp/CCTPAdapter.sol:CCTPAdapter ;;
    *) echo "" ;;
  esac
}

# The forge verify-contract command for one "key address" entry, or nothing when its side has verification off.
_verify_cmd() {
  local key="$1" addr="$2" side contract
  side="$(_side_for_key "$key")"
  contract="$(_contract_for_key "$key")"
  [[ -n "$side" && -n "$contract" ]] || return 0
  if [[ "$side" == reporter && "$REPORTER_VERIFY" != true ]] || [[ "$side" == adapter && "$ADAPTER_VERIFY" != true ]]; then
    return 0
  fi
  echo "forge verify-contract $addr $contract --rpc-url $(_rpc "$side") --guess-constructor-args --watch"
}

# When the run stops early: the commands that verify the contracts already created by this run.
print_unverified() {
  local entry cmd cmds=()
  ((${#NEW_KEYS[@]} > 0)) || return 0
  for entry in "${NEW_KEYS[@]}"; do
    cmd="$(_verify_cmd "${entry%% *}" "${entry#* }")"
    [[ -n "$cmd" ]] && cmds+=("$cmd")
  done
  ((${#cmds[@]} > 0)) || return 0
  echo "⚠️  The contracts this run created are not verified yet. Verify them before --handover:"
  printf '     %s\n' "${cmds[@]}"
}

# One forge verify-contract per contract created in this run, on the sides with verification on.
# A failure only warns: the route is deployed either way.
verify_new_contracts() {
  local entry key addr side contract cmd failed=()
  ((${#NEW_KEYS[@]} > 0)) || return 0
  VERIFYING=true
  for entry in "${NEW_KEYS[@]}"; do
    key="${entry%% *}" addr="${entry#* }"
    if [[ -z "$(_contract_for_key "$key")" ]]; then
      echo "⚠️  $key $addr: unknown contract, not verified"
      continue
    fi
    cmd="$(_verify_cmd "$key" "$addr")"
    [[ -n "$cmd" ]] || continue
    side="$(_side_for_key "$key")"
    contract="$(_contract_for_key "$key")"
    echo "🔍 Verifying $key $addr ($contract)"
    if ! forge verify-contract "$addr" "$contract" --rpc-url "$(_rpc "$side")" --guess-constructor-args --watch; then
      echo "⚠️  verification failed for $key $addr"
      failed+=("$cmd")
    fi
  done
  VERIFYING=false
  if ((${#failed[@]} > 0)); then
    echo "⚠️  ${#failed[@]} verification(s) failed. The route is deployed; verify the sources before --handover so the"
    echo "   governor can check them. Rerun:"
    printf '     %s\n' "${failed[@]}"
  fi
}

# One getter of a Vea contract, empty when the call fails. Only the first word is kept (cast may append " [3.6e3]").
_vea_get() {
  local v
  v="$(cast call --rpc-url "$1" "$2" "$3" 2>/dev/null)" || return 0
  printf '%s' "${v%% *}"
}
_vea_key() {
  local key="$1" val="$2" what="$3"
  if [[ -z "$val" ]]; then
    echo "❌ --vea needs $key (the Vea $what) in .env or the shell"
    exit 1
  fi
  if [[ ! "$val" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
    echo "❌ $key must be an address (0x and 40 hex digits), got: $val"
    exit 1
  fi
}

# VEA_INBOX (reporter chain) and VEA_OUTBOX (adapter chain) must be one Vea deployment. The Solidity checks see one
# chain each, so the pair is checked here, where both RPCs are known.
check_vea_pair() {
  local in out in_ep out_ep eo g ir or
  in="$(_env_get VEA_INBOX)" || exit 1
  out="$(_env_get VEA_OUTBOX)" || exit 1
  _vea_key VEA_INBOX "$in" "inbox on the reporter chain"
  _vea_key VEA_OUTBOX "$out" "outbox on the adapter chain"
  echo "🔎 Vea pair: VEA_INBOX $in (reporter chain), VEA_OUTBOX $out (adapter chain)"
  in_ep="$(_vea_get "$REPORTER_CHAIN" "$in" 'epochPeriod()(uint256)')"
  out_ep="$(_vea_get "$ADAPTER_CHAIN" "$out" 'epochPeriod()(uint256)')"
  if [[ -z "$in_ep" ]]; then
    echo "❌ VEA_INBOX $in answers no epochPeriod() on the reporter chain: not a Vea inbox (or the RPC call failed)"
    exit 1
  fi
  if [[ -z "$out_ep" ]]; then
    echo "❌ VEA_OUTBOX $out answers no epochPeriod() on the adapter chain: not a Vea outbox (or the RPC call failed)"
    exit 1
  fi
  if [[ "$in_ep" != "$out_ep" ]]; then
    echo "❌ VEA_INBOX $in and VEA_OUTBOX $out are not one Vea route: epochPeriod $in_ep on the inbox, $out_ep on the outbox"
    exit 1
  fi
  # An ArbToEth inbox names its own outbox.
  eo="$(_vea_get "$REPORTER_CHAIN" "$in" 'veaOutboxArbToEth()(address)')"
  if [[ -n "$eo" && "$(_lower "$eo")" != "$(_lower "$out")" ]]; then
    echo "❌ VEA_INBOX $in is an ArbToEth inbox for outbox $eo, not VEA_OUTBOX $out"
    exit 1
  fi
  # Gnosis routes: both sides name the same router, or the inbox names the outbox (Vea's devnet ArbToGnosis pair).
  for g in routerArbToGnosis routerGnosisToArb; do
    ir="$(_vea_get "$REPORTER_CHAIN" "$in" "$g()(address)")"
    or="$(_vea_get "$ADAPTER_CHAIN" "$out" "$g()(address)")"
    [[ -z "$ir" && -z "$or" ]] && continue
    if [[ -z "$ir" || -z "$or" ]]; then
      echo "❌ VEA_INBOX $in and VEA_OUTBOX $out are not one Vea route: $g() is '$ir' on the inbox, '$or' on the outbox"
      exit 1
    fi
    if [[ "$(_lower "$ir")" != "$(_lower "$or")" && "$(_lower "$ir")" != "$(_lower "$out")" ]]; then
      echo "❌ VEA_INBOX $in and VEA_OUTBOX $out are not one Vea route: $g() is $ir on the inbox, $or on the outbox"
      exit 1
    fi
  done
  echo "   Vea pair OK: epochPeriod $in_ep on both"
  # forge loads .env without overriding the environment, so the steps below use the pair checked here.
  export VEA_INBOX="$in" VEA_OUTBOX="$out"
}

# The CCTP keys, read once (shell, else .env) and exported, so the forge steps and check_cctp_pair see the same
# values. Only their form is checked here: the preflight checks each against its chain. Values are not printed.
CCTP_KEYS=(CCTP_REPORTER_TRANSMITTER CCTP_ADAPTER_TRANSMITTER CCTP_REPORTER_DOMAIN CCTP_ADAPTER_DOMAIN
  CCTP_MIN_FINALITY_THRESHOLD)
read_cctp_env() {
  local k v flag=--cctp
  $MODE_CHECK_CCTP && flag=--check-cctp
  for k in "${CCTP_KEYS[@]}"; do
    # A key exported blank is a mistake, not "use .env": _env_get would fall back to the .env value.
    if [[ -n "${!k+x}" && -z "${!k}" ]]; then
      echo "❌ $k is set but empty in the shell: unset it to use .env, or give it a value"
      exit 1
    fi
    v="$(_env_get "$k")" || exit 1
    if [[ -z "$v" ]]; then
      echo "❌ $flag needs $k in .env or the shell"
      exit 1
    fi
    if [[ "$k" == *_TRANSMITTER ]]; then
      [[ "$v" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "❌ $k must be an address, 0x and 40 hex digits (value not shown)"; exit 1; }
    else
      [[ "$v" =~ ^[0-9]+$ ]] || { echo "❌ $k must be a decimal number (value not shown)"; exit 1; }
    fi
    export "$k=$v"
  done
  # The pair check compares dispatcher() with DISPATCHER_ADDRESS: a duplicated or malformed value is refused here,
  # before any forge call, not after both contracts are broadcast.
  _dispatcher_address >/dev/null || exit 1
}

# The read-only command that checks the recorded CCTP pair again (no signer, no forge, nothing sent). The RPCs are
# shell-quoted, so the line can be pasted as printed even when an RPC URL holds & or ?.
_check_cctp_cmd() {
  printf 'script/deploy-route.sh --reporter-chain %q --adapter-chain %q --check-cctp' "$REPORTER_CHAIN" "$ADAPTER_CHAIN"
}

# DISPATCHER_ADDRESS as forge sees it in this run: the shell value when set (even blank), else .env. Prints nothing
# when it is unset, blank or zero (the deploy scripts then set no dispatcher).
_dispatcher_address() {
  local d
  if [[ -n "${DISPATCHER_ADDRESS+x}" ]]; then d="$DISPATCHER_ADDRESS"; else d="$(_env_get DISPATCHER_ADDRESS)" || return 1; fi
  [[ -n "$d" ]] || return 0
  if [[ ! "$d" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
    echo "❌ DISPATCHER_ADDRESS is not an address, 0x and 40 hex digits (value not shown)" >&2
    return 1
  fi
  [[ "$d" =~ ^0x0{40}$ ]] || printf '%s' "$d"
}

# One view of the CCTP pair check: `sig` on `addr` on the `side` chain must return exactly the ABI encoding of `want`
# (space-separated values of the comma-separated `types`). Raw return data is compared, so a domain 0 and cast's
# number formatting need no special case. A public RPC can lag or fail a read just after a deploy, so a failed read
# and a differing value are both read again (5 tries, 3 s apart) before they count. A value that still differs adds
# `fix` to CCTP_FIXES; a read that never returned a value counts in CCTP_UNREAD (not checked, not a mismatch).
CCTP_TRIES=5
CCTP_FIXES=()
CCTP_UNREAD=0
# " side:address " of each checked address that has no code: a view of it can never answer, so it is not read.
CCTP_NOCODE=""
_cctp_expect() {
  local label="$1" side="$2" addr="$3" types="$4" want_text="$5" fix="$6" want got shown seen="" try
  shift 6
  if [[ "$CCTP_NOCODE" == *" $side:$(_lower "$addr") "* ]]; then
    echo "   - $label: not read, $addr has no code (above)"
    return 1
  fi
  local -a want_vals=()
  read -r -a want_vals <<<"$want_text"
  if ! want="$(cast abi-encode "f($types)" "${want_vals[@]}" 2>/dev/null)"; then
    echo "❌ CCTP pair check: $label: cannot encode the expected ($types) $want_text"
    CCTP_FIXES+=("$label: the expected value does not encode as ($types): correct the .env key it comes from")
    return 1
  fi
  for ((try = 1; try <= CCTP_TRIES; try++)); do
    if got="$(cast call --rpc-url "$(_rpc "$side")" "$addr" "$@" 2>/dev/null)" && [[ "$got" =~ ^0x[0-9a-fA-F]+$ ]]; then
      if [[ "$(_lower "$got")" == "$(_lower "$want")" ]]; then
        echo "   OK $label: $want_text"
        return 0
      fi
      seen="$got"
    fi
    if ((try < CCTP_TRIES)); then sleep 3; fi
  done
  if [[ -n "$seen" ]]; then
    shown="$(cast abi-decode "f()($types)" "$seen" 2>/dev/null | tr '\n' ' ')" || shown=""
    shown="${shown% }"
    echo "❌ CCTP pair check: $label on the $side chain is ${shown:-$seen}, expected $want_text ($CCTP_TRIES reads)"
    CCTP_FIXES+=("$label: $fix")
  else
    echo "❌ CCTP pair check: $label: no answer from $addr on the $side chain after $CCTP_TRIES tries (NOT CHECKED)"
    CCTP_UNREAD=$((CCTP_UNREAD + 1))
  fi
  return 1
}

# A recorded contract or a transmitter key must have code on its chain. Code on any try is enough. Code read empty on
# every try (a lagging RPC can return none just after a deploy) is a difference with its own fix, not an unread value:
# no view of that address can ever answer. Any other outcome (a try with no answer, none with code) counts in
# CCTP_UNREAD, so the pair is NOT CHECKED; the views of that address are still read.
_cctp_code() {
  local name="$1" side="$2" addr="$3" fix="$4" code empty=0 try
  for ((try = 1; try <= CCTP_TRIES; try++)); do
    if code="$(cast code --rpc-url "$(_rpc "$side")" "$addr" 2>/dev/null)" && [[ "$code" =~ ^0x[0-9a-fA-F]*$ ]]; then
      [[ "$code" == 0x ]] || return 0
      empty=$((empty + 1))
    fi
    if ((try < CCTP_TRIES)); then sleep 3; fi
  done
  if ((empty < CCTP_TRIES)); then
    echo "❌ CCTP pair check: code of $name $addr on the $side chain: $empty of $CCTP_TRIES reads empty, the others no answer (NOT CHECKED)"
    CCTP_UNREAD=$((CCTP_UNREAD + 1))
    return 0
  fi
  echo "❌ CCTP pair check: $name $addr has no code on the $side chain ($CCTP_TRIES reads)"
  CCTP_FIXES+=("$name $addr has no code on the $side chain: $fix")
  CCTP_NOCODE="$CCTP_NOCODE $side:$(_lower "$addr") "
}

# The CCTP pair across both chains, after its steps or alone with --check-cctp: each deploy script reads back only
# its own chain. Nothing on chain ties the adapter's minimum to the reporter's threshold, so both are compared with
# CCTP_MIN_FINALITY_THRESHOLD. The reporter must also accept the route's Yaho and, when DISPATCHER_ADDRESS is set in
# this run, dispatch through it. Exits 0 only when every comparison passed; the contracts stay recorded either way.
check_cctp_pair() {
  local reporter adapter yaho dispatcher word
  reporter="$(jq -r '.cctpReporter // empty' "$ROUTE_FILE" 2>/dev/null)" || reporter=""
  adapter="$(jq -r '.cctpAdapter // empty' "$ROUTE_FILE" 2>/dev/null)" || adapter=""
  yaho="$(jq -r '.yaho // empty' "$ROUTE_FILE" 2>/dev/null)" || yaho=""
  if [[ ! "$reporter" =~ ^0x[0-9a-fA-F]{40}$ || ! "$adapter" =~ ^0x[0-9a-fA-F]{40}$ || ! "$yaho" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
    echo "❌ CCTP pair check: $ROUTE_FILE does not record yaho, cctpReporter and cctpAdapter"
    print_unverified
    exit 1
  fi
  dispatcher="$(_dispatcher_address)" || { print_unverified; exit 1; }
  CHECKING_CCTP=true
  CCTP_FIXES=()
  CCTP_UNREAD=0
  CCTP_NOCODE=""
  echo "🔎 CCTP pair: cctpReporter $reporter (reporter chain), cctpAdapter $adapter (adapter chain)"
  _cctp_code cctpReporter reporter "$reporter" "correct cctpReporter in $ROUTE_FILE"
  _cctp_code cctpAdapter adapter "$adapter" "correct cctpAdapter in $ROUTE_FILE"
  _cctp_code CCTP_REPORTER_TRANSMITTER reporter "$CCTP_REPORTER_TRANSMITTER" "correct CCTP_REPORTER_TRANSMITTER (.env or the shell)"
  _cctp_code CCTP_ADAPTER_TRANSMITTER adapter "$CCTP_ADAPTER_TRANSMITTER" "correct CCTP_ADAPTER_TRANSMITTER (.env or the shell)"
  # The adapter stores its reporter as bytes32(uint256(uint160(reporter))).
  word="0x000000000000000000000000${reporter#0x}"
  _cctp_expect "cctpReporter domains($ADAPTER_ID)" reporter "$reporter" "uint32,bool" "$CCTP_ADAPTER_DOMAIN true" \
    "governor: cctpReporter setDomainByChainId($ADAPTER_ID, $CCTP_ADAPTER_DOMAIN)" \
    "domains(uint256)" "$ADAPTER_ID" || true
  _cctp_expect "cctpAdapter sources($CCTP_REPORTER_DOMAIN)" adapter "$adapter" "uint256,bytes32,uint32" \
    "$REPORTER_ID $word $CCTP_MIN_FINALITY_THRESHOLD" \
    "governor: cctpAdapter setReporterByChain($REPORTER_ID, $CCTP_REPORTER_DOMAIN, $reporter, $CCTP_MIN_FINALITY_THRESHOLD), after unsetReporterByDomain(<domain>) when the domain or the chain id is mapped to another (README, CCTP)" \
    "sources(uint32)" "$CCTP_REPORTER_DOMAIN" || true
  _cctp_expect "cctpReporter minFinalityThreshold()" reporter "$reporter" "uint32" "$CCTP_MIN_FINALITY_THRESHOLD" \
    "governor: cctpReporter setMinFinalityThreshold($CCTP_MIN_FINALITY_THRESHOLD)" "minFinalityThreshold()" || true
  _cctp_expect "cctpReporter MESSAGE_TRANSMITTER()" reporter "$reporter" "address" "$CCTP_REPORTER_TRANSMITTER" \
    "immutable: redeploy that contract (then the adapter, which trusts it), unless CCTP_REPORTER_TRANSMITTER is the wrong one" \
    "MESSAGE_TRANSMITTER()" || true
  _cctp_expect "cctpAdapter MESSAGE_TRANSMITTER()" adapter "$adapter" "address" "$CCTP_ADAPTER_TRANSMITTER" \
    "immutable: redeploy that contract, unless CCTP_ADAPTER_TRANSMITTER is the wrong one" \
    "MESSAGE_TRANSMITTER()" || true
  _cctp_expect "CCTP_REPORTER_TRANSMITTER localDomain()" reporter "$CCTP_REPORTER_TRANSMITTER" "uint32" \
    "$CCTP_REPORTER_DOMAIN" "CCTP_REPORTER_DOMAIN or CCTP_REPORTER_TRANSMITTER in .env is wrong: correct it, then check again" \
    "localDomain()" || true
  _cctp_expect "CCTP_ADAPTER_TRANSMITTER localDomain()" adapter "$CCTP_ADAPTER_TRANSMITTER" "uint32" \
    "$CCTP_ADAPTER_DOMAIN" "CCTP_ADAPTER_DOMAIN or CCTP_ADAPTER_TRANSMITTER in .env is wrong: correct it, then check again" \
    "localDomain()" || true
  _cctp_expect "cctpReporter YAHO()" reporter "$reporter" "address" "$yaho" \
    "immutable: the reporter belongs to another Yaho than the route's; redeploy that contract" "YAHO()" || true
  if [[ -n "$dispatcher" ]]; then
    _cctp_expect "cctpReporter dispatcher()" reporter "$reporter" "address" "$dispatcher" \
      "deploy-route.sh --set-dispatcher (REPLACE_DISPATCHER=true to replace another dispatcher), or the governor's setDispatcher($dispatcher)" \
      "dispatcher()" || true
  else
    echo "   dispatcher() not compared: DISPATCHER_ADDRESS is not set in this run"
  fi
  CHECKING_CCTP=false
  if ((${#CCTP_FIXES[@]} > 0)); then
    if [[ -n "$CCTP_NOCODE" ]]; then
      echo "❌ CCTP pair check failed: ${#CCTP_FIXES[@]} difference(s), an address without code among them. Both contracts"
      echo "   stay recorded in $ROUTE_FILE. Correct each:"
    else
      echo "❌ CCTP pair check failed: ${#CCTP_FIXES[@]} value(s) differ. Both contracts are deployed and recorded in"
      echo "   $ROUTE_FILE. Correct each:"
    fi
    printf '     %s\n' "${CCTP_FIXES[@]}"
    if ((CCTP_UNREAD > 0)); then
      echo "   $CCTP_UNREAD other read(s) got no answer and are NOT CHECKED."
    fi
    echo "   Then check the pair again (no signer, nothing sent): $(_check_cctp_cmd)"
    print_unverified
    exit 1
  fi
  if ((CCTP_UNREAD > 0)); then
    echo "❌ CCTP pair NOT CHECKED: $CCTP_UNREAD read(s) got no answer after $CCTP_TRIES tries; no value read differed."
    echo "   Both contracts are deployed and recorded in $ROUTE_FILE. Check the pair once the RPCs answer (no signer,"
    echo "   nothing sent): $(_check_cctp_cmd)"
    print_unverified
    exit 1
  fi
  echo "   CCTP pair OK"
}

# ----------------------------
# --check-cctp: the recorded CCTP pair only, read-only
# ----------------------------
if $MODE_CHECK_CCTP; then
  read_cctp_env
  check_cctp_pair
  exit 0
fi

# ----------------------------
# --set-dispatcher
# ----------------------------
if $MODE_SET_DISPATCHER; then
  echo "🔵 Setting the dispatcher on the route's reporters"
  run_step reporter script/route/SetDispatcher.s.sol:SetDispatcher
  simulate reporter script/route/SetDispatcher.s.sol:SetDispatcher "SetDispatcher check()" --sig "check()"
  echo "✅ Dispatcher set and checked"
  exit 0
fi

# ----------------------------
# --handover
# ----------------------------
if $MODE_HANDOVER; then
  # Both chains report before the run stops.
  SIM_FAILED=false
  (simulate reporter script/route/HandOver.s.sol:HandOver "HandOver simulation") || SIM_FAILED=true
  (simulate adapter script/route/HandOver.s.sol:HandOver "HandOver simulation") || SIM_FAILED=true
  if $SIM_FAILED; then
    echo "❌ HandOver refused on at least one chain (both sides reported above): nothing was broadcast"
    exit 1
  fi
  echo "🔵 Handing over the reporter chain"
  run_step reporter script/route/HandOver.s.sol:HandOver
  echo "🔵 Handing over the adapter chain"
  run_step adapter script/route/HandOver.s.sol:HandOver
  simulate reporter script/route/HandOver.s.sol:HandOver "HandOver check()" --sig "check()"
  simulate adapter script/route/HandOver.s.sol:HandOver "HandOver check()" --sig "check()"
  echo "✅ Route handed over and checked on both chains"
  exit 0
fi

# ----------------------------
# Deploy: preflight of every selected bridge on both chains before the first broadcast
# ----------------------------
if $USE_VEA; then
  check_vea_pair
fi
if $USE_CCTP; then
  read_cctp_env
fi

ROUTE_BRIDGES="$(IFS=,; echo "${BRIDGES[*]}")"
export ROUTE_BRIDGES
# Both chains report before the run stops.
SIM_FAILED=false
(simulate reporter script/route/Preflight.s.sol:Preflight "Preflight ($ROUTE_BRIDGES)" --sig "reporter()") || SIM_FAILED=true
(simulate adapter script/route/Preflight.s.sol:Preflight "Preflight ($ROUTE_BRIDGES)" --sig "adapter()") || SIM_FAILED=true
if $SIM_FAILED; then
  echo "❌ Preflight failed on at least one chain (both sides reported above): nothing was broadcast"
  exit 1
fi

# ----------------------------
# HASHI
# ----------------------------
if $USE_HASHI; then
  echo "🔵 Deploying Yaho(Hashi)"
  run_step reporter script/hashi/DeployYaho.s.sol:DeployYaho

  echo "🔵 Deploying Yaru(Hashi)"
  run_step adapter script/hashi/DeployYaru.s.sol:DeployYaru
fi

# ----------------------------
# LayerZero
# ----------------------------
if $USE_LZ; then
  echo "🔵 Deploying LayerZero Reporter"
  run_step reporter script/layerZero/DeployLZReporter.s.sol:DeployLZReporter

  echo "🔵 Deploying LayerZero Adapter"
  run_step adapter script/layerZero/DeployLZAdapter.s.sol:DeployLZAdapter

  echo "🔵 Configuring LayerZero Reporter"
  run_step reporter script/layerZero/ConfigureLZReporter.s.sol:ConfigureLZReporter
fi

# ----------------------------
# VEA
# ----------------------------
if $USE_VEA; then
  echo "🔵 Deploying Vea Adapter"
  run_step adapter script/vea/DeployVeaAdapter.s.sol:DeployVeaAdapter

  echo "🔵 Deploying Vea Reporter"
  run_step reporter script/vea/DeployVeaReporter.s.sol:DeployVeaReporter

  echo "🔵 Configuring Vea Adapter"
  run_step adapter script/vea/DeployVeaAdapter.s.sol:SetupVeaAdapter
fi

# ----------------------------
# CCIP
# ----------------------------
if $USE_CCIP; then
  echo "🔵 Deploying CCIP Reporter"
  run_step reporter script/ccip/DeployCCIPReporter.s.sol:DeployCCIPReporter

  echo "🔵 Deploying CCIP Adapter"
  run_step adapter script/ccip/DeployCCIPAdapter.s.sol:DeployCCIPAdapter
fi

# ----------------------------
# DeBridge
# ----------------------------
if $USE_DEBRIDGE; then
  echo "🔵 Deploying DeBridge Reporter"
  run_step reporter script/deBridge/DeployDeBridgeReporter.s.sol:DeployDeBridgeReporter

  echo "🔵 Deploying DeBridge Adapter"
  run_step adapter script/deBridge/DeployDeBridgeAdapter.s.sol:DeployDeBridgeAdapter
fi

# ----------------------------
# Axelar
# ----------------------------
if $USE_AXELAR; then
  echo "🔵 Deploying Axelar Reporter"
  run_step reporter script/axelar/DeployAxelarReporter.s.sol:DeployAxelarReporter

  echo "🔵 Deploying Axelar Adapter"
  run_step adapter script/axelar/DeployAxelarAdapter.s.sol:DeployAxelarAdapter
fi

# ----------------------------
# CCTP (the reporter first: the adapter trusts it)
# ----------------------------
if $USE_CCTP; then
  echo "🔵 Deploying CCTP Reporter"
  run_step reporter script/cctp/DeployCCTPReporter.s.sol:DeployCCTPReporter

  echo "🔵 Deploying CCTP Adapter"
  run_step adapter script/cctp/DeployCCTPAdapter.s.sol:DeployCCTPAdapter

  check_cctp_pair
fi

verify_new_contracts

# The next step depends on this run: with DISPATCHER_ADDRESS set, its reporters already dispatch through the gateway.
DISPATCHER_SET="$(_dispatcher_address 2>/dev/null)" || DISPATCHER_SET=""
if [[ -n "$DISPATCHER_SET" ]]; then
  echo "✅ Chain pair deployment complete. Each reporter deployed in this run points at DISPATCHER_ADDRESS $DISPATCHER_SET."
  echo "   Next: --handover, when the route moves to its governor (README)."
else
  echo "✅ Chain pair deployment complete. Next: deploy the gateway, then --set-dispatcher, then --handover (README)."
fi
