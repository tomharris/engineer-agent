#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
PYTHONPATH=scripts python3 -B tests/spend_test.py
export EA_AGENT_DIR="$(mktemp -d)" EA_WORKFLOW_BUDGET='{"workflow":"2"}'
trap 'rm -rf "$EA_AGENT_DIR"' EXIT
mkdir "$EA_AGENT_DIR/state"
call() {
  python3 scripts/workflow_spend.py "$EA_AGENT_DIR/state" org/api#4 api browser "$EA_AGENT_DIR/model" --output-format stream-json --max-budget-usd 2
}
cat > "$EA_AGENT_DIR/model" <<'MODEL'
#!/bin/bash
echo '{"type":"result","total_cost_usd":0}'
MODEL
chmod +x "$EA_AGENT_DIR/model"
call
echo 'echo missing' >> "$EA_AGENT_DIR/model"
call
if call; then exit 1; fi
bash scripts/jobs-ctl.sh workflows | grep -Fx 'workflow org/api#4 spent=0 unknown=2 remaining=0'
