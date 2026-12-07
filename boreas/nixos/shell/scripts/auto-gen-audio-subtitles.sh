#!/usr/bin/env bash

# Generate transcripts/subtitles from audio files via whisper.cpp (whisper-cli
# from the `whisper-cpp-vulkan` package). Runs on the NVIDIA GPU by default.
# genVidSubtitlesWithWhisper calls this function to make its subtitles.

# Portable single-line prompt (bash + zsh). Defined here so this script is
# usable on its own, but harmless to redefine if the video script is also loaded.
_prompt() {
	printf '%s' "$1" >&2
	IFS= read -r "${2:-REPLY}"
}

_require_option_value() {
	local option_name="$1"
	local option_value="${2-}"

	if [[ -z "$option_value" || "$option_value" == -* ]]; then
		echo "Error: Option $option_name requires a value"
		return 1
	fi
}

function genAudioSubtitlesWithWhisper() {
	local input_file=""
	local model="large-v3-turbo"
	local language="en"
	local subtitle_format="all"
	local gpu_device="auto"
	local initial_prompt=""
	local organize_files=true
	local model_dir="${XDG_CACHE_HOME:-$HOME/.cache}/whisper.cpp"
	local help_text="Usage: genAudioSubtitlesWithWhisper -i input.mp3 [-m model] [-l language] [-f format] [-d device] [-p prompt] [-n] [-h]

Options:
    -i, --input     Input audio file (required). Any format ffmpeg can read.
    -m, --model     whisper.cpp model (default: large-v3-turbo)
                    Options: tiny, base, small, medium (each also as .en),
                    large-v1, large-v2, large-v3, large-v3-turbo, and
                    quantized variants such as large-v3-turbo-q5_0.
                    Stored in $model_dir, downloaded on first use.
    -l, --language  Language code (default: en; 'English' also works).
                    Use 'auto' to detect.
    -f, --format    Output format (default: all)
                    Options: srt, vtt, txt, json, lrc, csv, all
                    all = txt + srt + vtt + json + lrc
    -d, --device    Compute device (default: auto)
                    auto = the NVIDIA GPU (falls back to Vulkan device 0)
                    N    = Vulkan device index (0 is the Intel iGPU here)
                    cpu  = no GPU
    -p, --prompt    Initial prompt to steer the spelling of names and terms,
                    e.g. \"Kubernetes, PostgreSQL, gRPC\". Prefer technical
                    terms: company names in the prompt can get forced into
                    places where nobody said them.
    -n, --no-organize  Don't organize files into a directory (default: organize)
    -h, --help      Show this help

File Organization:
    By default, creates a directory next to the input audio containing the
    transcript outputs. The original audio is not moved or copied.
    - audio_basename/
      ├── audio_basename.srt
      ├── audio_basename.vtt
      └── audio_basename.txt

Examples:
    genAudioSubtitlesWithWhisper -i interview.mp3
    genAudioSubtitlesWithWhisper -i lecture.m4a -f srt -m medium.en
    genAudioSubtitlesWithWhisper -i standup.m4a -p \"Kafka, Postgres, idempotency\"
    genAudioSubtitlesWithWhisper -i podcast.opus -n   # dump next to source"

	while [[ $# -gt 0 ]]; do
		case $1 in
		-i | --input | -m | --model | -l | --language | -f | --format | -d | --device | -p | --prompt)
			_require_option_value "$1" "${2-}" || {
				echo "$help_text"
				return 1
			}
			case $1 in
			-i | --input) input_file="$2" ;;
			-m | --model) model="$2" ;;
			-l | --language) language="$2" ;;
			-f | --format) subtitle_format="$2" ;;
			-d | --device) gpu_device="$2" ;;
			-p | --prompt) initial_prompt="$2" ;;
			esac
			shift 2
			;;
		-n | --no-organize)
			organize_files=false
			shift
			;;
		-h | --help)
			echo "$help_text"
			return 0
			;;
		*)
			echo "Error: Unknown option $1"
			echo "$help_text"
			return 1
			;;
		esac
	done

	if [[ -z "$input_file" ]]; then
		echo "Error: Input file is required"
		echo "$help_text"
		return 1
	fi

	if [[ ! -f "$input_file" ]]; then
		echo "Error: Input file '$input_file' does not exist"
		return 1
	fi

	# Map the output format to whisper-cli flags (it writes <-of path>.<ext>)
	local format_flags=()
	case "$subtitle_format" in
	srt) format_flags=(-osrt) ;;
	vtt) format_flags=(-ovtt) ;;
	txt) format_flags=(-otxt) ;;
	json) format_flags=(-oj) ;;
	lrc) format_flags=(-olrc) ;;
	csv) format_flags=(-ocsv) ;;
	all) format_flags=(-otxt -osrt -ovtt -oj -olrc) ;;
	*)
		echo "❌ Error: Invalid subtitle format '$subtitle_format' (tsv and ass are not supported by whisper.cpp)"
		echo "Valid formats: srt vtt txt json lrc csv all"
		return 1
		;;
	esac

	# whisper-cli wants language codes; other codes pass through
	case "$language" in
	[Ee]nglish) language="en" ;;
	esac

	# Validate model (warning only; the download step is the source of truth)
	case "${model%-q[58]_[01]}" in
	tiny | tiny.en | base | base.en | small | small.en | small.en-tdrz | medium | medium.en | large-v1 | large-v2 | large-v3 | large-v3-turbo) ;;
	*) echo "⚠️  Warning: '$model' may not be a valid whisper.cpp model" ;;
	esac

	if [[ ! "$gpu_device" =~ ^(auto|cpu|[0-9]+)$ ]]; then
		echo "⚠️  Invalid device '$gpu_device', falling back to 'auto'"
		gpu_device="auto"
	fi

	# Dependency check
	local dep
	for dep in whisper-cli ffmpeg; do
		if ! command -v "$dep" &>/dev/null; then
			echo "❌ Error: Missing dependency: $dep"
			echo "whisper-cli comes from the whisper-cpp-vulkan package; install it and ffmpeg via Home Manager"
			return 1
		fi
	done

	# Resolve paths
	input_file="$(realpath "$input_file")"
	local input_dir input_basename input_name
	input_dir="$(dirname "$input_file")"
	input_basename="$(basename "$input_file")"
	input_name="${input_basename%.*}"

	# Decide output dir
	local work_dir="$input_dir"
	if [[ "$organize_files" == true ]]; then
		work_dir="$input_dir/$input_name"

		echo "📁 Setting up project directory: $work_dir"

		if [[ -d "$work_dir" ]]; then
			echo "⚠️  Directory already exists: $work_dir"
			local reply=""
			_prompt "Continue and potentially overwrite files? [y/N]: " reply
			if [[ ! $reply =~ ^[Yy] ]]; then
				echo "❌ Operation cancelled"
				return 1
			fi
		fi
	fi

	# Model: download on first use (the downloader writes into the cwd). A
	# name it half-matches (e.g. 'turbo') saves an HTTP error page, so check
	# for the ggml magic bytes.
	local model_file="$model_dir/ggml-$model.bin"
	if [[ ! -f "$model_file" ]]; then
		echo "⬇️  Downloading model '$model' to $model_dir"
		if ! mkdir -p "$model_dir" ||
			! (cd "$model_dir" && whisper-cpp-download-ggml-model "$model") ||
			[[ "$(head -c 4 "$model_file" 2>/dev/null)" != "lmgg" ]]; then
			rm -f "$model_file"
			echo "❌ Error: Could not download model '$model'"
			return 1
		fi
	fi

	# Device: whisper-cli uses Vulkan device 0 (the Intel iGPU here) unless
	# told otherwise, so find the NVIDIA index in its startup log.
	local device_flags=() device_label="cpu"
	if [[ "$gpu_device" == "cpu" ]]; then
		device_flags=(--no-gpu)
	else
		local vulkan_devices
		vulkan_devices="$(whisper-cli --help 2>&1 | grep '^ggml_vulkan: [0-9][0-9]* = ')"
		if [[ "$gpu_device" == "auto" ]]; then
			gpu_device="$(printf '%s\n' "$vulkan_devices" | grep -m 1 'NVIDIA' | sed 's/^ggml_vulkan: \([0-9]*\) = .*/\1/')"
			if [[ -z "$gpu_device" ]]; then
				echo "⚠️  Warning: No NVIDIA Vulkan device found, using device 0"
				gpu_device=0
			fi
		fi
		device_flags=(-dev "$gpu_device")
		device_label="Vulkan $gpu_device: $(printf '%s\n' "$vulkan_devices" | grep "^ggml_vulkan: $gpu_device = " | sed 's/^ggml_vulkan: [0-9]* = \([^|]*[^| ]\) *|.*/\1/')"
	fi

	if ! mkdir -p "$work_dir"; then
		echo "❌ Error: Could not create directory: $work_dir"
		return 1
	fi

	echo "📋 Configuration:"
	echo "  📁 Input: $input_file"
	echo "  🗂️  Output dir: $work_dir"
	echo "  🤖 Whisper model: $model"
	echo "  🗣️  Language: $language"
	echo "  📝 Format: $subtitle_format"
	echo "  🎮 Device: $device_label"
	[[ -z "$initial_prompt" ]] || printf '  💬 Prompt: %s\n' "$initial_prompt"
	echo ""

	# whisper.cpp needs 16 kHz mono 16-bit WAV. It goes in a temp dir that is
	# removed on every exit path; the subshell's trap covers Ctrl-C.
	local tmp_dir
	tmp_dir="$(mktemp -d -t whisper-audio.XXXXXX)" || return 1

	local whisper_cmd=(
		whisper-cli
		-m "$model_file"
		-f "$tmp_dir/audio.wav"
		-l "$language"
		-t 8
		"${device_flags[@]}"
		"${format_flags[@]}"
		-of "$work_dir/$input_name"
	)
	[[ -z "$initial_prompt" ]] || whisper_cmd+=(--prompt "$initial_prompt")

	local rc=0
	(
		trap 'rm -rf "$tmp_dir"; exit 130' INT TERM HUP

		echo "🎵 Converting to 16 kHz mono WAV..."
		ffmpeg -nostdin -loglevel error -y -i "$input_file" \
			-ar 16000 -ac 1 -c:a pcm_s16le "$tmp_dir/audio.wav" || {
			echo "❌ Error: ffmpeg could not convert the audio"
			exit 1
		}

		echo "🔧 Running: ${whisper_cmd[*]}"
		echo ""

		# The ggml log is long: keep it aside and show only the useful lines.
		"${whisper_cmd[@]}" 2>"$tmp_dir/whisper.log" || {
			echo ""
			echo "❌ Error: whisper-cli failed. Last log lines:"
			tail -n 20 "$tmp_dir/whisper.log"
			exit 1
		}

		echo ""
		grep -E 'whisper_backend_init_gpu: (using|no GPU)|whisper_print_timings: +total time' "$tmp_dir/whisper.log" |
			sed 's/^/  🔎 /'
	) || rc=$?
	rm -rf "$tmp_dir"
	[[ $rc -eq 0 ]] || return "$rc"

	echo ""
	echo "✅ Transcription complete"
	echo "📊 Outputs in: $work_dir"
	local outfile
	for outfile in "$work_dir/$input_name".*; do
		[[ -f "$outfile" && "$outfile" != "$input_file" ]] || continue
		echo "  📝 $(basename "$outfile") ($(du -h "$outfile" | cut -f1))"
	done
}
