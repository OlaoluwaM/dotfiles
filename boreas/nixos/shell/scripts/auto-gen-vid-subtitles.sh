#!/usr/bin/env bash

# Escape a path for use inside an ffmpeg filter argument (e.g. `subtitles=`).
# libavfilter treats `:`, `,`, `[`, `]`, `'`, and `\` specially in filter graphs.
_ffmpeg_filter_escape() {
	local s="$1"
	s="${s//\\/\\\\}"
	s="${s//:/\\:}"
	s="${s//\'/\\\'}"
	s="${s//,/\\,}"
	s="${s//\[/\\[}"
	s="${s//\]/\\]}"
	printf '%s' "$s"
}

# Portable single-line prompt (bash + zsh). Usage: _prompt "Question? " var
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

function genVidSubtitlesWithWhisper() {
	local input_file=""
	local output_file=""
	local model="large-v3-turbo"
	local language="en"
	local burn_in=false
	local subtitle_format="vtt"
	local gpu_device="auto"
	local initial_prompt=""
	local video_codec="copy"
	local organize_files=true
	local help_text="Usage: genVidSubtitlesWithWhisper -i input.mp4 [-o output.mp4] [-m model] [-l language] [-f format] [-d device] [-p prompt] [-b] [-c codec] [-n] [-h]

Subtitles come from genAudioSubtitlesWithWhisper (whisper.cpp); see its -h
for models, languages, devices and prompts.

Options:
    -i, --input     Input video file (required)
    -o, --output    Output video file (default: input_subtitled.ext)
    -m, --model     whisper.cpp model (default: large-v3-turbo)
    -l, --language  Language code (default: en)
    -f, --format    Subtitle format (default: vtt)
                    Options: srt, vtt, ass (ass is converted from srt)
    -d, --device    Transcription device (default: auto = the NVIDIA GPU)
                    Options: auto, a Vulkan device index (0, 1, ...), cpu
    -p, --prompt    Initial prompt to steer the spelling of names and terms
    -b, --burn-in   Burn subtitles into video (default: false - adds as track)
    -c, --codec     Video codec for output (default: copy)
                    Options: copy, h264_nvenc, hevc_nvenc, libx264, libx265
    -n, --no-organize  Don't organize files into a directory (default: organize files)
    -h, --help      Show this help message

File Organization:
    By default, creates a directory next to the input video containing the
    processed outputs. The original video is not moved or copied.
    - original_video/
      ├── original_video_subtitled.ext (processed video)
      └── original_video.vtt (subtitle file)

Examples:
    genVidSubtitlesWithWhisper -i video.mp4
    genVidSubtitlesWithWhisper -i video.mp4 -o captioned.mp4 -m base.en -f vtt
    genVidSubtitlesWithWhisper -i video.mp4 -n  # Don't organize into directory
    genVidSubtitlesWithWhisper -i video.mov -b -c h264_nvenc  # Burn subs with NVENC encoding"

	# Parse command line arguments
	while [[ $# -gt 0 ]]; do
		case $1 in
		-i | --input | -o | --output | -m | --model | -l | --language | -f | --format | -d | --device | -p | --prompt | -c | --codec)
			_require_option_value "$1" "${2-}" || {
				echo "$help_text"
				return 1
			}
			case $1 in
			-i | --input) input_file="$2" ;;
			-o | --output) output_file="$2" ;;
			-m | --model) model="$2" ;;
			-l | --language) language="$2" ;;
			-f | --format) subtitle_format="$2" ;;
			-d | --device) gpu_device="$2" ;;
			-p | --prompt) initial_prompt="$2" ;;
			-c | --codec) video_codec="$2" ;;
			esac
			shift 2
			;;
		-b | --burn-in)
			burn_in=true
			shift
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

	# Check for required input file
	if [[ -z "$input_file" ]]; then
		echo "Error: Input file is required"
		echo "$help_text"
		return 1
	fi

	# Check if input file exists
	if [[ ! -f "$input_file" ]]; then
		echo "Error: Input file '$input_file' does not exist"
		return 1
	fi

	case "$subtitle_format" in
	srt | vtt | ass) ;;
	*)
		echo "❌ Error: Invalid subtitle format '$subtitle_format'"
		echo "Valid formats: srt vtt ass"
		return 1
		;;
	esac

	# Transcription is done by the audio script (sourced alongside this one).
	if ! typeset -f genAudioSubtitlesWithWhisper >/dev/null; then
		echo "❌ Error: genAudioSubtitlesWithWhisper is not defined"
		echo "Source auto-gen-audio-subtitles.sh as well (.shell-env does this)"
		return 1
	fi

	if ! command -v ffmpeg &>/dev/null; then
		echo "❌ Error: Missing dependency: ffmpeg"
		return 1
	fi

	# Get absolute path for input file
	input_file="$(realpath "$input_file")"
	local input_dir
	input_dir="$(dirname "$input_file")"
	local input_basename
	input_basename="$(basename "$input_file")"
	local input_name="${input_basename%.*}"
	local input_ext="${input_basename##*.}"

	# The audio function makes the project dir (and asks before reusing one),
	# so work_dir matches where it writes <input_name>.<format>.
	local work_dir="$input_dir"
	local project_dir=""
	local audio_organize_flag=(-n)
	if [[ "$organize_files" == true ]]; then
		project_dir="$input_dir/$input_name"
		work_dir="$project_dir"
		audio_organize_flag=()
	fi

	# Process the original in place; only outputs land in the project dir.
	local working_input_file="$input_file"
	local temp_subtitle="$work_dir/${input_name}.${subtitle_format}"
	local final_output_file="$work_dir/${input_name}_subtitled.${input_ext}"
	if [[ -n "$output_file" ]]; then
		if [[ "$organize_files" == true ]]; then
			# Custom output name → place it in the project dir
			final_output_file="$work_dir/$(basename "$output_file")"
		else
			final_output_file="$output_file"
		fi
	fi

	local output_ext
	output_ext="$(printf '%s' "${final_output_file##*.}" | tr '[:upper:]' '[:lower:]')"

	# Check NVENC support if using hardware encoding
	if [[ "$video_codec" =~ nvenc ]]; then
		echo "🔍 Checking NVENC support..."
		if ffmpeg -hide_banner -encoders 2>/dev/null | grep -q "$video_codec"; then
			echo "✅ Hardware encoder '$video_codec' available"
		else
			echo "⚠️  Warning: Hardware encoder '$video_codec' not available, falling back to libx264"
			video_codec="libx264"
		fi
	fi

	# Auto-select NVENC for burn-in operations if codec is 'copy'
	if [[ "$burn_in" == true && "$video_codec" == "copy" ]]; then
		if ffmpeg -hide_banner -encoders 2>/dev/null | grep -q "h264_nvenc"; then
			video_codec="h264_nvenc"
			echo "🚀 Auto-selected H.264 NVENC for burn-in operation"
		else
			video_codec="libx264"
			echo "🔄 Using CPU encoder libx264 for burn-in operation"
		fi
	fi

	echo "📋 Processing Configuration:"
	echo "  📁 Input: $working_input_file"
	echo "  📁 Output: $final_output_file"
	echo "  🗂️  Project directory: ${project_dir:-None (files in original location)}"
	echo "  📝 Subtitle format: $subtitle_format"
	echo "  🎬 Video codec: $video_codec"
	echo "  🔥 Burn-in subtitles: $burn_in"
	echo ""

	# Step 1: Generate subtitles (whisper.cpp; ass is converted from srt)
	echo "⚡ Step 1: Generating subtitles with whisper.cpp..."

	local whisper_format="$subtitle_format"
	[[ "$subtitle_format" != "ass" ]] || whisper_format="srt"

	local audio_cmd=(
		genAudioSubtitlesWithWhisper -i "$working_input_file"
		-m "$model" -l "$language" -d "$gpu_device" -f "$whisper_format"
		"${audio_organize_flag[@]}"
	)
	[[ -z "$initial_prompt" ]] || audio_cmd+=(-p "$initial_prompt")

	if ! "${audio_cmd[@]}"; then
		echo "❌ Error: Failed to generate subtitles"
		return 1
	fi

	if [[ "$subtitle_format" == "ass" ]]; then
		local srt_file="$work_dir/${input_name}.srt"
		if ! ffmpeg -nostdin -loglevel error -y -i "$srt_file" "$temp_subtitle"; then
			echo "❌ Error: Could not convert $srt_file to ass"
			return 1
		fi
		rm -f "$srt_file"
	fi

	# Check if subtitle file was created
	if [[ ! -f "$temp_subtitle" ]]; then
		echo "❌ Error: Subtitle file was not created at expected location: $temp_subtitle"
		return 1
	fi

	echo "✅ Subtitles generated: $temp_subtitle"
	echo ""

	# Step 2: Combine video and subtitles with GPU acceleration
	echo "⚡ Step 2: Processing video with ffmpeg (GPU accelerated)..."

	local ffmpeg_cmd=()

	if [[ "$burn_in" == true ]]; then
		echo "🔥 Burning subtitles into video..."

		# Escape the subtitle path for the libavfilter `subtitles=` argument.
		local esc_sub
		esc_sub="$(_ffmpeg_filter_escape "$temp_subtitle")"
		local audio_args=(-c:a copy)

		case "$output_ext" in
		mp4 | m4v | mov)
			audio_args=(-c:a aac -b:a 192k)
			;;
		esac

		case "$video_codec" in
		h264_nvenc)
			ffmpeg_cmd=(
				ffmpeg -y -hwaccel cuda -hwaccel_output_format cuda
				-i "$working_input_file"
				-vf "hwdownload,format=nv12,subtitles=$esc_sub,hwupload_cuda"
				-c:v h264_nvenc -preset p4 -tune hq -rc vbr -cq 23 -b:v 0 -maxrate 10M -bufsize 20M
			)
			;;
		hevc_nvenc)
			ffmpeg_cmd=(
				ffmpeg -y -hwaccel cuda -hwaccel_output_format cuda
				-i "$working_input_file"
				-vf "hwdownload,format=nv12,subtitles=$esc_sub,hwupload_cuda"
				-c:v hevc_nvenc -preset p4 -tune hq -rc vbr -cq 28 -b:v 0 -maxrate 8M -bufsize 16M
			)
			;;
		libx264)
			ffmpeg_cmd=(
				ffmpeg -y -i "$working_input_file"
				-vf "subtitles=$esc_sub"
				-c:v libx264 -preset medium -crf 23
			)
			;;
		libx265)
			ffmpeg_cmd=(
				ffmpeg -y -i "$working_input_file"
				-vf "subtitles=$esc_sub"
				-c:v libx265 -preset medium -crf 28
			)
			;;
		esac

		ffmpeg_cmd+=("${audio_args[@]}" "$final_output_file")

	else
		# Add subtitles as a separate track — pure stream copy, no decode needed.
		echo "📎 Adding subtitles as a separate track..."

		# Pick a subtitle codec compatible with the output container.
		local subtitle_codec="mov_text"

		case "$output_ext" in
		mp4 | m4v | mov)
			subtitle_codec="mov_text"
			;;
		mkv | *)
			case "$subtitle_format" in
			ass) subtitle_codec="ass" ;;
			vtt) subtitle_codec="webvtt" ;;
			*) subtitle_codec="subrip" ;;
			esac
			;;
		esac

		ffmpeg_cmd=(
			ffmpeg -y
			-i "$working_input_file"
			-i "$temp_subtitle"
			-c:v copy -c:a copy
			-c:s "$subtitle_codec"
			"$final_output_file"
		)
	fi

	echo "🔧 Running: ${ffmpeg_cmd[*]}"

	if ! "${ffmpeg_cmd[@]}"; then
		echo "❌ Error: Failed to process video with ffmpeg"
		rm -f "$temp_subtitle"
		return 1
	fi

	echo "✅ Video processing complete"
	echo ""

	# Display project structure and file information
	if [[ "$organize_files" == true ]]; then
		echo "📊 Project Structure:"
		echo "📁 $project_dir/"
		echo "  ├── 🎬 $(basename "$final_output_file") (subtitled video)"
		echo "  └── 📝 $(basename "$temp_subtitle") (subtitle file)"
		echo "📹 Source: $working_input_file"
		echo ""
		echo "📏 Project directory size: $(du -sh "$project_dir" | cut -f1)"
	else
		echo "📊 Generated Files:"
		echo "  🎬 Subtitled video: $final_output_file"
		echo "  📝 Subtitle file ($subtitle_format): $temp_subtitle"
	fi

	# Show individual file sizes
	echo ""
	echo "📏 Individual File Sizes:"
	echo "  📁 Source video: $(du -h "$working_input_file" | cut -f1)"
	echo "  📁 Subtitled video: $(du -h "$final_output_file" | cut -f1)"
	echo "  📝 Subtitle file: $(du -h "$temp_subtitle" | cut -f1)"
	echo ""

	# Clean up or organize final files
	if [[ "$organize_files" == true ]]; then
		echo "🗂️  All files organized in project directory: $project_dir"

		# Optionally create a README file
		local readme_file="$project_dir/README.md"
		cat >"$readme_file" <<EOF
# Subtitle Project: $input_name

## Source
- \`$working_input_file\`

## Files
- \`$(basename "$final_output_file")\` - Video with subtitles $([ "$burn_in" = true ] && echo "(burned-in)" || echo "(embedded track)")
- \`$(basename "$temp_subtitle")\` - Subtitle file ($subtitle_format format)

## Processing Details
- **Whisper Model**: $model (whisper.cpp)
- **Language**: $language
- **Transcription Device**: $gpu_device
- **Video Codec**: $video_codec
- **Subtitle Format**: $subtitle_format
- **Processing Date**: $(date)

$([ "$burn_in" = false ] && echo "## Viewing Subtitles
To view embedded subtitles, use a compatible video player like VLC and enable subtitle tracks in the player settings.")
EOF
		echo "📄 Created README.md with project details"
	else
		local reply=""
		_prompt "Keep the $subtitle_format subtitle file? [Y/n]: " reply
		if [[ $reply =~ ^[Nn] ]]; then
			rm -f "$temp_subtitle"
			echo "🗑️  Subtitle file removed"
		else
			echo "💾 Subtitle file kept for manual editing if needed"
		fi
	fi

	echo ""
	echo "🎉 Successfully created subtitled video!"

	if [[ "$organize_files" == true ]]; then
		echo "📁 Project location: $project_dir"
		echo "🎬 Main output: $final_output_file"
	else
		echo "🎬 Output file: $final_output_file"
	fi

	if [[ "$burn_in" == false ]]; then
		echo ""
		echo "ℹ️  Note: Subtitles are embedded as a track. Use a player like VLC to view them."
		echo "You may need to enable subtitles in your video player's settings."
	fi

	if [[ "$video_codec" =~ nvenc ]]; then
		echo "🚀 Used NVIDIA NVENC hardware encoding for optimal performance"
	fi
}
