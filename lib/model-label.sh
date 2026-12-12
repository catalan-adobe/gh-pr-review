# shellcheck shell=bash
# Public attribution for a Pi model ID. Only fixed family and class names can be published: no provider, version,
# deployment suffix or arbitrary alias. Pi can take unqualified IDs and IDs with more than one /.
model_attribution() { # <model-id>
	local id=${1##*/} family class=""
	# Pi can attach a thinking level to --model. It does not change the model or its public label.
	case "$id" in
	*:off | *:minimal | *:low | *:medium | *:high | *:xhigh | *:max) id=${id%:*} ;;
	esac
	id=$(printf '%s' "$id" | LC_ALL=C tr '[:upper:]' '[:lower:]')
	case "$id" in
	gpt | gpt-*)
		family=GPT
		case "-$id-" in
		*-astra-*) class=Astra ;;
		*-luna-*) class=Luna ;;
		*-sol-*) class=Sol ;;
		*-terra-*) class=Terra ;;
		*-codex-*) class=Codex ;;
		*-oss-*) class=OSS ;;
		*-pro-*) class=Pro ;;
		*-mini-*) class=Mini ;;
		*-nano-*) class=Nano ;;
		esac
		;;
	claude | claude-*)
		family=Claude
		case "-$id-" in
		*-opus-*) class=Opus ;;
		*-sonnet-*) class=Sonnet ;;
		*-haiku-*) class=Haiku ;;
		*-fable-*) class=Fable ;;
		esac
		;;
	gemini | gemini-*)
		family=Gemini
		case "-$id-" in
		*-neon-*) class=Neon ;;
		*-carbon-*) class=Carbon ;;
		*-hydrogen-*) class=Hydrogen ;;
		*-flash-lite-*) class="Flash Lite" ;;
		*-flash-*) class=Flash ;;
		*-pro-*) class=Pro ;;
		esac
		;;
	deepseek | deepseek-*) family=DeepSeek ;;
	gemma | gemma-*) family=Gemma ;;
	glm | glm-*) family=GLM ;;
	grok | grok-*) family=Grok ;;
	kimi | kimi-* | fw-kimi-*) family=Kimi ;;
	llama | llama-*) family=Llama ;;
	mai | mai-*) family=MAI ;;
	mistral | mistral-*) family=Mistral ;;
	qwen | qwen-* | qwen[0-9]*) family=Qwen ;;
	*) family="" ;;
	esac
	printf 'Prepared with AI assistance%s%s' "${family:+ · $family}" "${class:+ $class}"
}
