#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/model-label.sh
source "$root/lib/model-label.sh"

fail=0
while IFS='|' read -r id label; do
	want="Prepared with AI assistance${label:+ · $label}"
	got=$(model_attribution "$id")
	if [[ "$got" == "$want" ]]; then
		printf 'ok   %s\n' "$id"
	else
		printf 'FAIL %s: got %s, want %s\n' "$id" "$got" "$want"
		fail=1
	fi
done <<'CASES'
azure-openai/gpt-6.3-astra|GPT Astra
azure-openai-direct/gpt-6.2-astra|GPT Astra
github-copilot/gpt-5.6-luna|GPT Luna
github-copilot/gpt-5.6-sol|GPT Sol
gpt-6.1-terra|GPT Terra
azure-anthropic/claude-opus-5-5-fast|Claude Opus
openrouter/anthropic/claude-sonnet-5|Claude Sonnet
github-copilot/claude-haiku-5.5|Claude Haiku
github-copilot/gemini-4-neon|Gemini Neon
provider/Gemini-4-Carbon|Gemini Carbon
gemini-3.1-flash-lite-preview|Gemini Flash Lite
google/gemini-2.5-flash-lite|Gemini Flash Lite
google/gemini-2.5-flash-lite:high|Gemini Flash Lite
gpt-6.2-astra:xhigh|GPT Astra
github-copilot/gemini-4-neon:off|Gemini Neon
provider/gpt-5.5-private|GPT
provider/gpt-6-astral|GPT
provider/claude-7-neon|Claude
provider/private-model-opus|
|
CASES
exit "$fail"
