;;; audio-cpp.el --- Speech recognition and synthesis via audio.cpp -*- lexical-binding: t; -*-

;; Copyright (C) 2022 Imran Khan.
;; Copyright (C) 2026 audio-cpp.el contributors.

;; Author: Imran Khan <imran@khan.ovh>
;; Maintainer: Chetan Koneru <hadoopchetan@gmail.com>
;; Assisted-by: Gemini:gemini-4-argon
;; Assisted-by: Codex:GPT-6
;; Version: 0.3.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: multimedia, convenience
;; URL: https://github.com/ChetanKoneru/audio-cpp.el

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:
;;
;; Speech-to-text and text-to-speech from Emacs using the audio.cpp HTTP
;; server (https://github.com/0xShug0/audio.cpp).
;;
;; This package is a port of natrys/whisper.el: the recording, insertion,
;; hook and buffer handling code is kept, while the inference backend was
;; replaced by audio.cpp's REST API.  Compared with whisper.el:
;;
;; - There is no whisper.cpp install or model download; audio.cpp loads
;;   models from its own server configuration.
;; - `audio-cpp-model' is the model id from the server config (the `id'
;;   field), not a GGML filename.
;; - Transcription is a multipart upload to /v1/audio/transcriptions.  The
;;   detailed endpoint adds word timestamps and speaker labels, and the
;;   streaming endpoint is supported for models configured for streaming.
;; - A local server can be started and stopped from Emacs, or a remote
;;   audio.cpp server / OpenAI-compatible endpoint can be used.
;; - Live dictation can show provisional words at point and settle them at
;;   pauses; a minor mode adds tap/hold voice keys.
;; - Voice commands edit by verb and target, format text, move around, add
;;   Org/Markdown headings and items, and can be extended with regexps.
;;   Corrections are learned, and commands can be given while dictating by
;;   saying a wake word.
;;
;; Requires curl and a running audio.cpp server.  Capture uses FFmpeg or
;; the optional miniaudio helper; media conversion requires FFmpeg.  Set
;; `audio-cpp-baseurl' to the server URL and `audio-cpp-model' to a model
;; id from its configuration.  Start dictation with `audio-cpp-run',
;; transcribe media with `audio-cpp-file', and enable `audio-cpp-mode'
;; for F7/F8/F9 voice keys.  `audio-cpp-speak' reads the active region
;; or prompts for text; it requires a server TTS model and an audio player.
;; Set `audio-cpp-details' for timestamps and speaker labels.
;;
;; See the repository README for server setup and model-specific notes.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)
(require 'audio-cpp-languages)
(require 'audio-cpp-commands)

;;; User facing options

(defgroup audio-cpp nil
  "Speech recognition and synthesis using an audio.cpp server."
  :group 'multimedia
  :prefix "audio-cpp-")

(require 'audio-cpp-miniaudio)

(defcustom audio-cpp-server-mode 'remote
  "How to reach the audio.cpp transcription/speech API.

- `remote': use an already running audio.cpp server (default).
- `local': start `audiocpp_server' from Emacs when needed.
- `openai': use an OpenAI-compatible transcription API.

All three modes send the same multipart transcription request.  The
`openai' mode additionally requires `audio-cpp-api-key'."
  :type '(choice (const :tag "Remote audio.cpp server" remote)
                 (const :tag "Local audio.cpp server" local)
                 (const :tag "OpenAI-compatible API" openai))
  :group 'audio-cpp)

(defcustom audio-cpp-baseurl "http://127.0.0.1:8080"
  "Base URL of the audio.cpp server.

Do not include a trailing slash or the `/v1/audio' path; both are added
automatically.  A base URL that already ends in `/v1' or `/v1/audio' is
also accepted.  For OpenAI use something like
\"https://api.openai.com/v1\"."
  :type 'string
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-api-key nil
  "Bearer token sent with every request.

Not needed for a stock local audio.cpp server.  Required in `openai'
server mode."
  :type '(choice (const :tag "No API key" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-model nil
  "Model id configured on the audio.cpp server.

This is the `id' field of an entry in the server's `models' array, not
the model family or the GGUF filename.  For example, with this config:

  {\"models\": [{\"id\": \"qwen3-asr\", \"family\": \"qwen3_asr\", ...}]}

set this to \"qwen3-asr\".  In `openai' server mode use an API model
such as \"whisper-1\".

For convenience, a filesystem path to a model is also accepted and is
resolved to the matching server model id through `/v1/models'.  Using
the id directly avoids that lookup."
  :type '(choice (const :tag "Not set" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-language "en"
  "Language code sent to the server.

Set it to \"auto\" (or nil) to omit the `language' field and let the
model detect the language.  Some models want regional tags, for example
Nemotron uses \"en-US\".  See `audio-cpp-select-language'."
  :type '(choice (const :tag "Automatic detection" "auto")
                 (const :tag "Not sent" nil)
                 string)
  :group 'audio-cpp)

(defcustom audio-cpp-prompt nil
  "Optional recognition prompt (hotwords, spellings, context).

Sent as the multipart `prompt' field when non-nil.  Not every model
honours it."
  :type '(choice (const :tag "None" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-stream nil
  "Whether to request server-sent transcription events.

Set this to non-nil for a model configured with `\"mode\": \"streaming\"'
on the server.  The final transcript is inserted as usual; streaming
only changes how the server delivers it.  Not supported together with
the detailed endpoint."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-details nil
  "Whether to use the detailed transcription endpoint by default.

The details endpoint returns the same `text' plus word timestamps,
segments, speaker turns and the detected language when the model
produces them.  Use `audio-cpp-run-details' or `audio-cpp-file-details'
for one-off detailed requests, or set this variable to non-nil to make
all requests detailed."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-recording-timeout 300
  "Number of seconds after which recording stops automatically.

Set to nil to record until `audio-cpp-run' is called again.  Ignored
when transcribing an existing media file."
  :type '(choice integer (const nil))
  :group 'audio-cpp)

(defcustom audio-cpp-sample-rate 16000
  "Sample rate of the WAV file uploaded to the server.

16000 Hz mono is a safe default for most ASR models.  audio.cpp
resamples most inputs, but models such as Nemotron require 16 kHz mono."
  :type 'integer
  :group 'audio-cpp)

(defcustom audio-cpp-channels 1
  "Number of audio channels in the uploaded WAV file."
  :type 'integer
  :group 'audio-cpp)

(defcustom audio-cpp-input-format
  (pcase system-type
    ('gnu/linux (cond ((executable-find "pulseaudio") "pulse")
                      ((executable-find "pipewire-pulse") "pulse")
                      ((executable-find "pactl") "pulse")
                      (t "alsa")))
    ('darwin "avfoundation")
    ('windows-nt "dshow")
    (_ nil))
  "FFmpeg input format used for microphone recording.

Typical values are \"pulse\" or \"alsa\" on Linux, \"avfoundation\" on
macOS and \"dshow\" on Windows.  This is ignored when a media file is
transcribed."
  :type '(choice (const :tag "Not set" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-input-device
  (pcase system-type
    ('gnu/linux "default")
    ('darwin ":0")
    (_ nil))
  "FFmpeg input device used for microphone recording.

On Linux the PulseAudio/PipeWire device is usually \"default\".  On
macOS use an AVFoundation index such as \":0\" or, more robustly, a
name such as \":MacBook Pro Microphone\" (index 0 is often a virtual
device such as Zoom's).  On Windows set a DirectShow name such as
\"audio=Microphone (USB Audio)\".  `audio-cpp-select-input-device'
lists the devices and sets this."
  :type '(choice (const :tag "Not set" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-ffmpeg-program "ffmpeg"
  "Program used to record and convert audio."
  :type 'string
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-ffmpeg-input-args nil
  "Extra FFmpeg input options, placed before `-i'.
Useful for synthetic or file inputs, for example `(\"-re\")' to read at
real time.  It is placed in both recording and live commands."
  :type '(repeat string)
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-curl-program "curl"
  "Program used to talk to the audio.cpp server."
  :type 'string
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-temp-file nil
  "WAV file used for recording and upload, or nil for a private temp file.

When nil, each recording session creates its own mode-0600 file in
the variable `temporary-file-directory' and deletes it during cleanup.
When set to a file path, that path is used instead (refusing symlinks)."
  :type '(choice (const :tag "Private temporary file per session" nil)
                 file)
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-insert-text-at-point t
  "Whether to insert the transcript at point in the current buffer.

When nil, the transcript is put in a separate buffer instead.  The
buffer is named by `audio-cpp-transcription-buffer-name-function'."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-display-transcription-buffer t
  "Whether to display the separate transcription buffer.

Only has an effect when `audio-cpp-insert-text-at-point' is nil.  Set it
to nil for non-interactive scripts that only use
`audio-cpp-after-transcription-hook'."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-transcription-buffer-name-function
  #'audio-cpp--timestamped-transcription-buffer-name
  "Function returning the name of the separate transcription buffer.

Set it to `audio-cpp--simple-transcription-buffer-name' for one fixed
buffer instead of a new timestamped buffer per run."
  :type 'function
  :group 'audio-cpp)

(defcustom audio-cpp-return-cursor 'start
  "Where to put the cursor after inserting a transcript.

- nil: leave the cursor where it is
- `start': move to the start of the inserted text
- `end': move to the end of the inserted text"
  :type '(choice (const :tag "Stay where cursor is" nil)
                 (const :tag "At start of inserted text" start)
                 (const :tag "At end of inserted text" end))
  :group 'audio-cpp)

(defcustom audio-cpp-show-progress-in-mode-line t
  "Whether to show recording/transcribing indicators in the mode line."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-recording-indicator "🎤"
  "String shown at the insertion point while recording.

The indicator is displayed with an overlay, so it never becomes part
of the buffer text.  It is only shown when
`audio-cpp-insert-text-at-point' is non-nil.  Set this to nil to
disable the overlay; the mode-line indicator is controlled separately
by `audio-cpp-show-progress-in-mode-line'."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-before-transcription-hook
  '(audio-cpp--check-buffer-read-only-p)
  "Hook run before a transcription starts."
  :type 'hook
  :group 'audio-cpp)

(defcustom audio-cpp-after-transcription-hook nil
  "Hook run after the server response is received.

Each function runs in a temporary buffer containing the transcript as
its current buffer, with point at the beginning.  Functions may modify
the buffer; the resulting text is what gets inserted.  A function can
discard the transcript by emptying the buffer."
  :type 'hook
  :group 'audio-cpp)

(defcustom audio-cpp-after-insert-hook nil
  "Hook run after the transcript has been inserted.

The hook runs in the buffer that received the text."
  :type 'hook
  :group 'audio-cpp)

;;; Local server options

(defcustom audio-cpp-server-command "audiocpp_server"
  "Program (and optionally leading arguments) that starts the server.

May be a string or a list.  Use an absolute path if the binary is not
on the variable `exec-path'."
  :type '(choice string (repeat string))
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-server-config nil
  "Path to the audio.cpp server JSON config file.

Passed as `--config' when Emacs starts a local server.  Relative paths
are expanded against `default-directory'.  See the audio.cpp server
README for the format; an ASR entry is enough for transcription."
  :type '(choice (const :tag "No config" nil) file)
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-server-args nil
  "Extra arguments passed to `audiocpp_server'.

For example, `(\"--backend\" \"cuda\" \"--log\")'.  `--config',
`--host' and `--port' are added automatically from
`audio-cpp-server-config' and `audio-cpp-baseurl'."
  :type '(repeat string)
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-server-startup-timeout 30
  "Seconds to wait for a locally started server to answer /health."
  :type 'number
  :group 'audio-cpp)

(defcustom audio-cpp-server-log-buffer-name "*audio-cpp-server*"
  "Buffer receiving stdout from a locally started server."
  :type 'string
  :group 'audio-cpp)

(defcustom audio-cpp-server-error-buffer-name "*audio-cpp-server-errors*"
  "Buffer receiving stderr from a locally started server."
  :type 'string
  :group 'audio-cpp)

;;; Detailed / live / TTS options

(defcustom audio-cpp-result-buffer-name "*audio-cpp-result*"
  "Buffer used by `audio-cpp-show-last-result'."
  :type 'string
  :group 'audio-cpp)

(defcustom audio-cpp-live-buffer-name "*audio-cpp-live*"
  "Buffer showing partial text during live transcription."
  :type 'string
  :group 'audio-cpp)

(defcustom audio-cpp-live-display-buffer t
  "Whether to display the live transcription buffer while recording.
When `audio-cpp-live-inline' is non-nil, text is shown in the target
buffer instead and this separate buffer is only kept updated."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-terminal-newline-policy 'space
  "How to handle line breaks in text sent to terminal emulators.
The default `space' prevents a multi-line transcript from submitting
multiple shell commands.  Set this to `keep' to preserve line breaks."
  :type '(choice (const :tag "Replace line breaks with spaces" space)
                 (const :tag "Keep line breaks" keep))
  :group 'audio-cpp)

(defcustom audio-cpp-live-inline t
  "Whether live transcription appears in the target buffer while speaking.
Provisional words are shown as an overlay and committed at pauses,
using `audio-cpp-live-settle-delay'.  Set it to nil for the older
separate-buffer behaviour."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-live-settle-delay 1.5
  "Seconds without a new live delta before provisional text is committed.
This is the approximate pause that ends a stretch of dictation."
  :type 'number
  :group 'audio-cpp)

(defcustom audio-cpp-dictation-streaming t
  "Whether pushed-to-talk dictation uses the live endpoint for streaming models.
When the selected model is configured with `\"mode\": \"streaming\"',
words appear while speaking.  Offline models use ordinary recording."
  :type 'boolean
  :group 'audio-cpp)

(defcustom audio-cpp-live-query-params nil
  "Extra query parameters for the live transcription endpoint.

An alist of string keys and values, for example
`((\"idle_timeout_ms\" . \"60000\"))'.  These are merged into the
defaults built from the language, sample rate and channel settings, so
a matching key overrides the default.  See the audio.cpp
`/v1/audio/transcriptions/live' documentation for the available
timeouts and limits."
  :type '(alist :key-type string :value-type string)
  :group 'audio-cpp)

(defcustom audio-cpp-tts-model nil
  "Model id used by the text-to-speech commands.

Falls back to `audio-cpp-model' when nil.  On an audio.cpp server this
is the id of a TTS entry; in `openai' mode use a speech model such as
\"gpt-4o-mini-tts\"."
  :type '(choice (const :tag "Use audio-cpp-model" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-tts-voice nil
  "Voice sent with speech requests.

For audio.cpp this may be a configured preset name, a reference-library
name, or a model-native voice id."
  :type '(choice (const :tag "Server default" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-tts-options nil
  "Model-specific speech options.

An alist or plist, encoded as the request's `options' object.  For
example, `((\"instruct\" . \"A calm narrator.\"))'."
  :type '(choice (const :tag "None" nil) alist plist)
  :group 'audio-cpp)

(defcustom audio-cpp-tts-response-format nil
  "Optional `response_format' for speech requests.

Leave it nil for the server default (WAV).  Setting \"json\" returns
base64 audio in JSON, which this package does not decode; only set it
when you know the server supports the value you need."
  :type '(choice (const :tag "Server default" nil) string)
  :group 'audio-cpp)

(defcustom audio-cpp-tts-player "ffplay"
  "Program used to play generated audio."
  :type 'string
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-tts-player-args '("-nodisp" "-autoexit" "-loglevel" "error")
  "Arguments passed to `audio-cpp-tts-player' before the audio file."
  :type '(repeat string)
  :risky t
  :group 'audio-cpp)

(defcustom audio-cpp-tts-keep-audio nil
  "Whether to keep generated speech files instead of deleting them."
  :type 'boolean
  :group 'audio-cpp)

;;; Internal variables

(defvar audio-cpp--stdout-buffer-name "*audio-cpp-stdout*")
(defvar audio-cpp--stderr-buffer-name "*audio-cpp-stderr*")
(defvar audio-cpp--ffmpeg-log-buffer-name "*audio-cpp-ffmpeg*")

(defvar audio-cpp--point-buffer nil)
(defvar audio-cpp--marker (make-marker))
(defvar audio-cpp--recording-process nil)
(defvar audio-cpp--transcribing-process nil)
(defvar audio-cpp--live-process nil)
(defvar audio-cpp--live-input-process nil)
(defvar audio-cpp--server-process nil)
(defvar audio-cpp--server-owned nil)

(defvar audio-cpp--input-file nil
  "Media file being transcribed, or nil when recording from the microphone.")

(defvar audio-cpp--details-request nil)
(defvar audio-cpp--stream-request nil)
(defvar audio-cpp--last-result nil
  "Alist with the most recent server result.")
(defvar audio-cpp--last-error nil)

(defvar audio-cpp--live-pending "")
(defvar audio-cpp--live-text "")
(defvar audio-cpp--live-partial nil)
(defvar audio-cpp--live-turns nil)
(defvar audio-cpp--live-displayed nil)
(defvar audio-cpp--recording-overlay nil
  "Overlay showing `audio-cpp-recording-indicator' while recording.")
(defvar audio-cpp--live-provisional ""
  "Live text not yet committed to the buffer.")
(defvar audio-cpp--live-raw-committed ""
  "Raw live text already committed, for matching the final transcript.")
(defvar audio-cpp--live-overlay nil
  "Overlay showing provisional live text in the target buffer.")
(defvar audio-cpp--live-settle-timer nil)
(defvar audio-cpp--live-inline-inserted nil)
(defvar audio-cpp--live-commit-start nil
  "Marker at the start of uncommitted/replaceable live dictation.")
(defvar audio-cpp--live-command-boundary nil
  "Buffer marker immediately after the most recently committed live command.")
(defvar audio-cpp--live-command-offset 0
  "Raw transcript offset immediately after the most recently committed command.")
(defvar audio-cpp--session-temp-file nil
  "Path to the active session's WAV file.")
(defvar audio-cpp--session-temp-owned nil
  "Non-nil when `audio-cpp--session-temp-file' was created for one session.")
(defvar audio-cpp--auth-config-file nil
  "Path to a temporary mode-0600 curl config file holding the auth header.")
(defvar audio-cpp--command-request nil
  "Non-nil when the current recording is a voice command.")
(defvar audio-cpp--model-mode-cache nil)
(defvar audio-cpp--model-mode-expirations nil)
(defvar audio-cpp--model-discovery-processes nil)

(defface audio-cpp-provisional
  '((t :inherit shadow))
  "Face for provisional live dictation."
  :group 'audio-cpp)

(defface audio-cpp-provisional-command
  '((t :inherit warning))
  "Face for provisional live text that starts a voice command."
  :group 'audio-cpp)

(defvar audio-cpp--mode-line-recording-indicator
  (propertize "🎙" 'face 'warning))
(defvar audio-cpp--mode-line-transcribing-indicator
  (propertize "⏳" 'face 'warning))

;;; Small helpers

(defun audio-cpp--base-url ()
  "Return `audio-cpp-baseurl' without trailing slashes.
Signal an error if the URL is empty or uses a non-HTTP(S) scheme."
  (let ((url (string-trim (or audio-cpp-baseurl ""))))
    (when (string-empty-p url)
      (user-error "Set `audio-cpp-baseurl' to the audio.cpp server URL"))
    (let ((scheme (url-type (url-generic-parse-url url))))
      (unless (member scheme '("http" "https"))
        (user-error "Unsupported URL scheme in `audio-cpp-baseurl': %s" url)))
    (replace-regexp-in-string "/+\\'" "" url)))

(defun audio-cpp--join-url (base path)
  "Join BASE and PATH with exactly one slash."
  (concat (replace-regexp-in-string "/+\\'" "" base)
          "/"
          (replace-regexp-in-string "\\`/+" "" path)))

(defun audio-cpp--api-url (route)
  "Return the audio API URL for ROUTE.

ROUTE is relative to `/v1/audio', for example \"transcriptions\" or
\"transcriptions/details\".  A base URL that already contains `/v1' or
`/v1/audio' is handled."
  (let ((base (audio-cpp--base-url)))
    (cond
     ((string-suffix-p "/v1/audio" base)
      (audio-cpp--join-url base route))
     ((string-suffix-p "/v1" base)
      (audio-cpp--join-url base (concat "audio/" route)))
     (t
      (audio-cpp--join-url base (concat "v1/audio/" route))))))

(defun audio-cpp--v1-url (suffix)
  "Return the API URL for SUFFIX under `/v1'."
  (let ((base (audio-cpp--base-url)))
    (cond
     ((string-suffix-p "/v1/audio" base)
      (audio-cpp--join-url (substring base 0 (- (length base)
                                                (length "/audio")))
                           suffix))
     ((string-suffix-p "/v1" base)
      (audio-cpp--join-url base suffix))
     (t
      (audio-cpp--join-url base (concat "v1/" suffix))))))

(defun audio-cpp--origin ()
  "Return scheme, host and port of `audio-cpp-baseurl'."
  (let ((base (audio-cpp--base-url)))
    (if (string-match "\\`\\([[:alpha:]][[:alnum:]+.-]*://[^/]+\\)" base)
        (match-string 1 base)
      base)))

(defun audio-cpp--health-url ()
  "Return the server /health URL."
  (audio-cpp--join-url (audio-cpp--origin) "health"))

(defun audio-cpp--server-host ()
  "Return the host a local server should bind to."
  (or (url-host (url-generic-parse-url (audio-cpp--base-url)))
      "127.0.0.1"))

(defun audio-cpp--server-port ()
  "Return the port a local server should bind to."
  (or (url-port (url-generic-parse-url (audio-cpp--base-url)))
      8080))

(defun audio-cpp--escape-curl-config-value (value)
  "Escape VALUE for a quoted curl config string."
  (replace-regexp-in-string
   "[\"\n\r\\]"
   (lambda (match)
     (pcase match
       ("\n" "")
       ("\r" "")
       (_ (concat "\\" match))))
   value t t))

(defun audio-cpp--delete-temp-file (file)
  "Delete temporary FILE, tolerating file-system cleanup errors."
  (condition-case nil
      (delete-file file)
    (file-error nil)))

(defun audio-cpp--cleanup-auth-config (&optional file)
  "Delete auth config FILE if it exists.
When FILE is nil, delete the compatibility file in
`audio-cpp--auth-config-file'.  Request cleanup passes its own FILE so it
does not remove another request's credentials."
  (let ((file (or file audio-cpp--auth-config-file)))
    (when (and (stringp file) (file-exists-p file))
      (audio-cpp--delete-temp-file file))
    (when (equal file audio-cpp--auth-config-file)
      (setq audio-cpp--auth-config-file nil))))

(defun audio-cpp--auth-headers (&optional request)
  "Return curl arguments for the configured API key.
Writes the bearer token to a mode-0600 curl config file so the key is
not exposed in process command-line arguments.  When REQUEST is non-nil,
leave ownership of the file to that request instead of the compatibility
`audio-cpp--auth-config-file' variable."
  (when (and (stringp audio-cpp-api-key)
             (not (string-empty-p audio-cpp-api-key)))
    (let ((file (with-file-modes #o600
                  (make-temp-file "audio-cpp-curl-" nil ".conf"))))
      (condition-case err
          (progn
            (with-temp-file file
              (insert (format "header = \"Authorization: Bearer %s\"\n"
                              (audio-cpp--escape-curl-config-value
                               audio-cpp-api-key))))
            (unless request
              (setq audio-cpp--auth-config-file file))
            (list "--config" file))
        (error
         (audio-cpp--delete-temp-file file)
         (signal (car err) (cdr err)))))))

(defun audio-cpp--prepare-temp-file ()
  "Return a safe WAV file path for the current recording session."
  (if (and (stringp audio-cpp-temp-file)
           (not (string-empty-p audio-cpp-temp-file)))
      (let ((file (expand-file-name audio-cpp-temp-file)))
        (when (file-symlink-p file)
          (user-error "Refusing to write to symlink `audio-cpp-temp-file': %s"
                      file))
        (setq audio-cpp--session-temp-file file
              audio-cpp--session-temp-owned nil)
        file)
    (let ((file (with-file-modes #o600
                  (make-temp-file "emacs-audio-cpp-" nil ".wav"))))
      (setq audio-cpp--session-temp-file file
            audio-cpp--session-temp-owned t)
      file)))

(defun audio-cpp--active-temp-file ()
  "Return the WAV file path for the active session."
  (or audio-cpp--session-temp-file
      (and (stringp audio-cpp-temp-file)
           (expand-file-name audio-cpp-temp-file))
      (audio-cpp--prepare-temp-file)))

(defun audio-cpp--quote-curl-file (file)
  "Format FILE for curl's `-F file=@...' argument."
  (let ((expanded (expand-file-name file)))
    (if (string-match-p "[,;\"\\]" expanded)
        (concat "@\""
                (replace-regexp-in-string "\\([\"\\]\\)" "\\\\\\1" expanded)
                "\"")
      (concat "@" expanded))))

(defun audio-cpp--required-model ()
  "Return `audio-cpp-model' or signal a helpful error."
  (or audio-cpp-model
      (user-error "Set `audio-cpp-model' to a model id configured on the audio.cpp server")))

(defun audio-cpp--model-path-p (model)
  "Return non-nil when MODEL looks like a filesystem path, not an id."
  (and (stringp model)
       (or (file-name-absolute-p model)
           (string-prefix-p "~" model)
           (string-match-p "\\.gguf\\'" model)
           (string-match-p "\\`[[:alpha:]]:/" model))))

(defun audio-cpp--resolve-model-id (model)
  "Resolve filesystem model path MODEL to a configured server model id."
  (let* ((target (expand-file-name model))
         (entries (audio-cpp--fetch-model-entries))
         (ids (delq nil (mapcar (lambda (entry) (alist-get 'id entry))
                                entries)))
         (match
          (cl-find-if
           (lambda (entry)
             (let ((path (alist-get 'path entry)))
               (and (stringp path)
                    (let ((path (expand-file-name path)))
                      (or (string= path target)
                          (string-prefix-p (file-name-as-directory path)
                                           target))))))
           entries)))
    (if match
        (alist-get 'id match)
      (user-error
       "`%s' is a model path, not a server model id.  Use `M-x audio-cpp-select-model'%s"
       model
       (if ids
           (concat " (available: " (string-join ids ", ") ")")
         "")))))

(defun audio-cpp--model-id (&optional model)
  "Return the server model id for MODEL.

MODEL defaults to `audio-cpp-model'.  A filesystem path is resolved
through the server's `/v1/models' response."
  (let ((model (or model (audio-cpp--required-model))))
    (if (audio-cpp--model-path-p model)
        (audio-cpp--resolve-model-id model)
      model)))

(defun audio-cpp--cache-model-mode (base id mode lifetime)
  "Cache MODE for ID at BASE for LIFETIME seconds."
  (let ((key (cons base id)))
    (setf (alist-get key audio-cpp--model-mode-cache nil nil #'equal) mode
          (alist-get key audio-cpp--model-mode-expirations nil nil #'equal)
          (+ (float-time) lifetime))))

(defun audio-cpp--cache-model-entries (base entries &optional requested)
  "Cache ENTRIES from BASE, including an absent REQUESTED model."
  (dolist (entry entries)
    (audio-cpp--cache-model-mode base (alist-get 'id entry)
				 (alist-get 'mode entry) 60))
  (when (and requested
             (not (cl-find requested entries :key (lambda (entry) (alist-get 'id entry))
                           :test #'equal)))
    (audio-cpp--cache-model-mode base requested nil 5)))

(defun audio-cpp--model-cache-fresh-p (key)
  "Return non-nil if the mode cache for KEY has not expired."
  (> (or (alist-get key audio-cpp--model-mode-expirations nil nil #'equal) 0)
     (float-time)))

(defun audio-cpp--model-mode ()
  "Return the selected model's mode, discovering it synchronously if needed.
Interactive dictation uses background discovery instead of this function."
  (let* ((id (audio-cpp--model-id))
         (base (audio-cpp--base-url))
         (key (cons base id)))
    (unless (and (assoc key audio-cpp--model-mode-cache)
                 (audio-cpp--model-cache-fresh-p key))
      (condition-case err
          (audio-cpp--cache-model-entries base (audio-cpp--fetch-model-entries) id)
        (error
         (audio-cpp--cache-model-mode base id nil 5)
         (signal (car err) (cdr err)))))
    (alist-get key audio-cpp--model-mode-cache nil nil #'equal)))

(defun audio-cpp--refresh-model-mode (base id)
  "Refresh ID's mode from BASE in the background, caching failures briefly."
  (let ((key (cons base id)))
    (unless (process-live-p
             (alist-get key audio-cpp--model-discovery-processes nil nil #'equal))
      (let* ((output (generate-new-buffer " *audio-cpp-model-discovery*"))
             (auth-file nil))
        (condition-case err
            (let* ((auth (audio-cpp--auth-headers t))
                   (url (audio-cpp--v1-url "models")))
              (setq auth-file (cadr auth))
              (setf (alist-get key audio-cpp--model-discovery-processes nil nil #'equal)
                    (make-process
                     :name "audio-cpp-model-discovery" :buffer output :noquery t
                     :connection-type 'pipe :coding 'utf-8
                     :command (append (list audio-cpp-curl-program "--silent" "--fail"
                                            "--connect-timeout" "1" "--max-time" "3")
                                      auth (list url))
                     :sentinel
                     (lambda (process _event)
                       (when (memq (process-status process) '(exit signal failed closed))
                         (unwind-protect
                             (condition-case nil
                                 (if (and (eq (process-status process) 'exit)
                                          (zerop (process-exit-status process))
                                          (buffer-live-p output))
                                     (audio-cpp--cache-model-entries
                                      base (with-current-buffer output
                                             (alist-get 'data
                                                        (audio-cpp--parse-json
                                                         (buffer-string)))) id)
                                   (audio-cpp--cache-model-mode base id nil 5))
                               (error (audio-cpp--cache-model-mode base id nil 5)))
                           (when auth-file (audio-cpp--cleanup-auth-config auth-file))
                           (when (buffer-live-p output) (kill-buffer output))
                           (setf (alist-get key audio-cpp--model-discovery-processes
                                            nil nil #'equal) nil)))))))
          (error
           (audio-cpp--cache-model-mode base id nil 5)
           (when auth-file (audio-cpp--cleanup-auth-config auth-file))
           (when (buffer-live-p output) (kill-buffer output))
           (message "audio-cpp: model discovery unavailable: %s" (error-message-string err))))))))

(defun audio-cpp--streaming-model-p ()
  "Return non-nil if cached metadata identifies a streaming model.
Refresh missing or stale metadata without blocking a dictation key.
An unknown model uses ordinary recording until discovery completes."
  (let* ((id (audio-cpp--required-model))
         (base (audio-cpp--base-url))
         (key (cons base id)))
    (unless (audio-cpp--model-cache-fresh-p key)
      (audio-cpp--refresh-model-mode base id))
    (equal (alist-get key audio-cpp--model-mode-cache nil nil #'equal) "streaming")))

(defun audio-cpp--language-field ()
  "Return the language code to send, or nil to omit the field."
  (when (and (stringp audio-cpp-language)
             (not (string-empty-p audio-cpp-language))
             (not (string= audio-cpp-language "auto")))
    audio-cpp-language))

(defun audio-cpp--buffer-string-safe (name)
  "Return the contents of buffer NAME, or nil if it does not exist."
  (when (get-buffer name)
    (with-current-buffer name
      (buffer-string))))

(defun audio-cpp--timestamped-transcription-buffer-name ()
  "Return a new transcription buffer name based on the timestamp."
  (format "*audio-cpp-%s*" (format-time-string "%Y%m%d%H%M%S")))

(defun audio-cpp--simple-transcription-buffer-name ()
  "Return a fixed transcription buffer name."
  "*audio-cpp-transcription*")

(defun audio-cpp--check-buffer-read-only-p ()
  "Error out if the current buffer is read-only."
  (when (and audio-cpp-insert-text-at-point
             buffer-read-only
             (not (memq major-mode '(ghostel-mode vterm-mode))))
    (user-error "Buffer is read-only, can't insert text here")))

;;; Mode line

(defun audio-cpp--mode-line-indicator (phase)
  "Return the mode line indicator for PHASE."
  (if (eq phase 'recording)
      audio-cpp--mode-line-recording-indicator
    audio-cpp--mode-line-transcribing-indicator))

(defun audio-cpp--setup-mode-line (command phase)
  "Show or hide the PHASE indicator according to COMMAND."
  (when audio-cpp-show-progress-in-mode-line
    (let ((indicator `(t ,(audio-cpp--mode-line-indicator phase))))
      (if (eq command :show)
          (cl-pushnew indicator global-mode-string :test #'equal)
        (setq global-mode-string (delete indicator global-mode-string))))
    (force-mode-line-update t)))

(defun audio-cpp--hide-recording-overlay ()
  "Remove the recording indicator overlay."
  (when (overlayp audio-cpp--recording-overlay)
    (delete-overlay audio-cpp--recording-overlay))
  (setq audio-cpp--recording-overlay nil))

(defun audio-cpp--show-recording-overlay ()
  "Show `audio-cpp-recording-indicator' at the insertion marker.

The overlay is only created when text is being inserted at point and
the marker still refers to a live buffer."
  (audio-cpp--hide-recording-overlay)
  (when (and audio-cpp-recording-indicator
             audio-cpp-insert-text-at-point
             (markerp audio-cpp--marker)
             (marker-position audio-cpp--marker))
    (let ((buffer (marker-buffer audio-cpp--marker)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (let ((position (marker-position audio-cpp--marker)))
            (setq audio-cpp--recording-overlay
                  (make-overlay position position buffer t t))
            (overlay-put audio-cpp--recording-overlay
                         'before-string
                         (propertize audio-cpp-recording-indicator
                                     'face 'warning))))))))

;;; JSON, responses and errors

(defun audio-cpp--parse-json (string)
  "Parse JSON STRING into an alist."
  (json-parse-string (or string "")
                     :object-type 'alist
                     :array-type 'list
                     :null-object nil
                     :false-object nil))

(defun audio-cpp--result-text (result)
  "Return the trimmed `text' field of RESULT."
  (string-trim (or (alist-get 'text result) "")))

(defun audio-cpp--error-message (body)
  "Extract a human-readable error from JSON BODY."
  (when (and (stringp body) (not (string-empty-p (string-trim body))))
    (let ((json (condition-case nil
                    (audio-cpp--parse-json body)
                  (error nil))))
      (when (listp json)
        (let ((err (alist-get 'error json)))
          (cond
           ((stringp err) err)
           ((listp err) (or (alist-get 'message err)
                            (alist-get 'type err)))
           ((stringp (alist-get 'message json))
            (alist-get 'message json))))))))

(defun audio-cpp--process-failure-message ()
  "Build a failure message from the last subprocess output."
  (let* ((stdout (audio-cpp--buffer-string-safe audio-cpp--stdout-buffer-name))
         (stderr (audio-cpp--buffer-string-safe audio-cpp--stderr-buffer-name))
         (body-error (audio-cpp--error-message stdout)))
    (string-trim
     (or (and body-error (not (string-empty-p body-error)) body-error)
         (and stderr (not (string-empty-p (string-trim stderr)))
              (string-trim stderr))
         (and stdout (not (string-empty-p (string-trim stdout)))
              (string-trim stdout))
         "the request failed"))))

(defun audio-cpp--report-failure (format-string &rest args)
  "Report a failed request described by FORMAT-STRING and ARGS."
  (let ((message-text (apply #'format format-string args)))
    (setq audio-cpp--last-error message-text)
    (message "audio-cpp: %s" message-text)
    (let ((stderr (get-buffer audio-cpp--stderr-buffer-name)))
      (when (and stderr (> (buffer-size stderr) 0))
        (display-buffer stderr)))
    (ding)))

(defun audio-cpp--parse-transcription-response (raw)
  "Parse a plain transcription response RAW."
  (let ((result (audio-cpp--parse-json raw)))
    (unless (and (listp result) (assq 'text result))
      (error "Unexpected server response: %s"
             (string-trim (or raw ""))))
    result))

(defun audio-cpp--sse-events (string)
  "Return the parsed data events in SSE STRING."
  (let (events)
    (dolist (line (split-string (or string "") "\r?\n"))
      (when (string-prefix-p "data:" line)
        (let ((payload (string-trim (substring line 5))))
          (unless (or (string-empty-p payload)
                      (string= payload "[DONE]"))
            (push (audio-cpp--parse-json payload) events)))))
    (nreverse events)))

(defun audio-cpp--parse-sse-result (raw)
  "Build a normalized result alist from SSE transcription RAW.

Handles `transcript.text.delta', `transcript.text.done',
`transcript.text.partial' and the diarization events documented by
audio.cpp."
  (let ((events (audio-cpp--sse-events raw))
        (text "")
        (done nil)
        (partial nil)
        (turns nil))
    (dolist (event events)
      (let ((type (alist-get 'type event)))
        (cond
         ((equal type "transcript.text.delta")
          (setq text (concat text (or (alist-get 'delta event) ""))))
         ((equal type "transcript.text.partial")
          (setq partial (or (alist-get 'text event) partial)))
         ((equal type "transcript.text.done")
          (setq done event
                text (or (alist-get 'text event) text)))
         ((equal type "diarization.delta")
          (setq turns (append turns (alist-get 'speaker_turns event))))
         ((equal type "diarization.done")
          (setq done event
                turns (or (alist-get 'speaker_turns event) turns)))
         ((equal type "error")
          (let ((err (alist-get 'error event)))
            (error "Server error: %s"
                   (or (and (listp err) (alist-get 'message err))
                       (and (stringp err) err)
                       "unknown error")))))))
    (when (and done (string-empty-p text) partial)
      (setq text partial))
    (unless (or done
                (not (string-empty-p text))
                turns)
      (error "Server returned no transcription events"))
    (let ((result (list (cons 'text text))))
      (when done
        (dolist (key '(language timing sample_rate))
          (let ((value (alist-get key done)))
            (when value
              (push (cons key value) result)))))
      (when turns
        (push (cons 'speaker_turns turns) result))
      result)))

(defun audio-cpp--result-has-details-p (result)
  "Return non-nil when RESULT contains detail arrays."
  (or (alist-get 'words result)
      (alist-get 'segments result)
      (alist-get 'speaker_turns result)))

;;; Result formatting

(defun audio-cpp--format-span (item rate)
  "Format start/end samples of ITEM as seconds using RATE."
  (let ((start (alist-get 'start_sample item))
        (end (alist-get 'end_sample item)))
    (cond
     ((and (numberp start) (numberp end) (> rate 0))
      (format "%.2f-%.2fs" (/ (float start) rate) (/ (float end) rate)))
     ((and (numberp start) (> rate 0))
      (format "%.2fs" (/ (float start) rate)))
     (t "?"))))

(defun audio-cpp--format-confidence (item)
  "Format the confidence of ITEM, if present."
  (let ((confidence (alist-get 'confidence item)))
    (if (numberp confidence)
        (format " (%.2f)" confidence)
      "")))

(defun audio-cpp--format-timing (timing)
  "Format a server TIMING object."
  (when timing
    (let ((parts
           (delq nil
                 (list (let ((wall (alist-get 'wall_ms timing)))
                         (and (numberp wall) (format "wall %.1f ms" wall)))
                       (let ((duration (alist-get 'audio_duration_ms timing)))
                         (and (numberp duration)
                              (format "audio %.1f ms" duration)))
                       (let ((rtf (alist-get 'rtf timing)))
                         (and (numberp rtf) (format "RTF %.2f" rtf)))
                       (let ((ttft (alist-get 'ttft_ms timing)))
                         (and (numberp ttft) (format "TTFT %.1f ms" ttft)))))))
      (when parts
        (string-join parts ", ")))))

(defun audio-cpp--format-result (result)
  "Return a readable, multi-line rendering of RESULT."
  (let* ((text (audio-cpp--result-text result))
         (language (alist-get 'language result))
         (timing (audio-cpp--format-timing (alist-get 'timing result)))
         (rate (or (alist-get 'sample_rate result) audio-cpp-sample-rate))
         (words (alist-get 'words result))
         (segments (alist-get 'segments result))
         (turns (alist-get 'speaker_turns result))
         (lines nil))
    (unless (string-empty-p text)
      (push text lines)
      (push "" lines))
    (when language
      (push (format "Language: %s" language) lines))
    (when timing
      (push (format "Timing: %s" timing) lines))
    (when (or language timing)
      (push "" lines))
    (when words
      (push "Words:" lines)
      (dolist (word words)
        (push (format "  %s  %s%s"
                      (audio-cpp--format-span word rate)
                      (or (alist-get 'word word) "")
                      (audio-cpp--format-confidence word))
              lines))
      (push "" lines))
    (when segments
      (push "Segments:" lines)
      (dolist (segment segments)
        (push (format "  %s  %s%s"
                      (audio-cpp--format-span segment rate)
                      (or (alist-get 'text segment) "")
                      (audio-cpp--format-confidence segment))
              lines))
      (push "" lines))
    (when turns
      (push "Speaker turns:" lines)
      (dolist (turn turns)
        (push (format "  %s  %s%s%s"
                      (or (alist-get 'speaker_id turn) "speaker")
                      (audio-cpp--format-span turn rate)
                      (audio-cpp--format-confidence turn)
                      (if (alist-get 'text turn)
                          (concat "  " (alist-get 'text turn))
                        ""))
              lines))
      (push "" lines))
    (string-trim-right (string-join (nreverse lines) "\n"))))

(defun audio-cpp--display-result (result)
  "Show RESULT in `audio-cpp-result-buffer-name'."
  (let ((buffer (get-buffer-create audio-cpp-result-buffer-name)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (audio-cpp--format-result result))
        (goto-char (point-min)))
      (unless (derived-mode-p 'special-mode)
        (special-mode)))
    (display-buffer buffer)))

;;;###autoload
(defun audio-cpp-show-last-result ()
  "Display the most recent transcription result with its details."
  (interactive)
  (unless audio-cpp--last-result
    (user-error "No audio.cpp result yet"))
  (audio-cpp--display-result audio-cpp--last-result))

;;; Local server management

(defun audio-cpp--server-executable-p (program)
  "Return non-nil when PROGRAM can be executed."
  (or (and (file-name-absolute-p program) (file-executable-p program))
      (executable-find program)))

(defun audio-cpp--server-command ()
  "Return the full command used to start `audiocpp_server'."
  (let* ((base (if (listp audio-cpp-server-command)
                   audio-cpp-server-command
                 (list audio-cpp-server-command)))
         (program (car base)))
    (unless (audio-cpp--server-executable-p program)
      (user-error "Can't find the audio.cpp server executable `%s'; set `audio-cpp-server-command'"
                  program))
    (append base
            (when audio-cpp-server-config
              (list "--config" (expand-file-name audio-cpp-server-config)))
            (list "--host" (audio-cpp--server-host)
                  "--port" (number-to-string (audio-cpp--server-port)))
            audio-cpp-server-args)))

(defun audio-cpp-server-running-p ()
  "Return non-nil when a local server process started by Emacs is live."
  (and (processp audio-cpp--server-process)
       (process-live-p audio-cpp--server-process)
       t))

(defun audio-cpp-recording-p ()
  "Return non-nil when audio-cpp is recording a file."
  (and (process-live-p audio-cpp--recording-process) t))

(defun audio-cpp-transcribing-p ()
  "Return non-nil when audio-cpp is transcribing."
  (and (process-live-p audio-cpp--transcribing-process) t))

(defun audio-cpp-live-p ()
  "Return non-nil when live transcription is running."
  (and (process-live-p audio-cpp--live-process) t))

(defun audio-cpp--health-p ()
  "Return non-nil when the server answers /health successfully."
  (condition-case nil
      (with-temp-buffer
        (eq 0 (call-process audio-cpp-curl-program nil t nil
                            "--silent" "--fail" "--max-time" "2"
                            (audio-cpp--health-url))))
    (error nil)))

(defun audio-cpp--terminal-event-p (process event)
  "Return non-nil if PROCESS has ended, using EVENT for synthetic callers."
  (if (processp process)
      (memq (process-status process) '(exit signal closed failed))
    (string-match-p "finished\\|exited\\|killed\\|terminated\\|interrupt" event)))

(defun audio-cpp--start-server ()
  "Start a local audio.cpp server process."
  (setq audio-cpp--model-mode-cache nil audio-cpp--model-mode-expirations nil)
  (let ((log (get-buffer-create audio-cpp-server-log-buffer-name))
        (err (get-buffer-create audio-cpp-server-error-buffer-name)))
    (with-current-buffer log (erase-buffer))
    (with-current-buffer err (erase-buffer))
    (setq audio-cpp--server-process
          (make-process
           :name "audio-cpp-server"
           :command (audio-cpp--server-command)
           :connection-type 'pipe
           :buffer log
           :stderr err
           :coding 'utf-8
           :noquery t
           :sentinel
           (lambda (process event)
             (when (and (eq process audio-cpp--server-process)
                        (audio-cpp--terminal-event-p process event))
               (setq audio-cpp--server-owned nil)
               (remove-hook 'kill-emacs-hook #'audio-cpp--stop-owned-server)))))
    (setq audio-cpp--server-owned t)
    (add-hook 'kill-emacs-hook #'audio-cpp--stop-owned-server)
    (message "audio-cpp: starting server: %s"
             (string-join (audio-cpp--server-command) " "))))

(defun audio-cpp--wait-for-server ()
  "Wait until the local server answers /health, or signal an error."
  (let ((deadline (+ (float-time) audio-cpp-server-startup-timeout))
        (healthy nil))
    (while (and (not healthy)
                (< (float-time) deadline))
      (setq healthy (audio-cpp--health-p))
      (unless healthy
        (unless (audio-cpp-server-running-p)
          (let ((error-text (audio-cpp--buffer-string-safe
                             audio-cpp-server-error-buffer-name)))
            (setq audio-cpp--server-owned nil)
            (user-error "The audio.cpp server exited during startup%s"
                        (if (and error-text
                                 (not (string-empty-p (string-trim error-text))))
                            (concat ":\n" (string-trim error-text))
                          ""))))
        (accept-process-output nil 0.25)))
    (unless healthy
      (audio-cpp-server-stop)
      (user-error "The audio.cpp server did not become ready within %s seconds"
                  audio-cpp-server-startup-timeout))))

(defun audio-cpp--ensure-server ()
  "Make sure a server is available for `local' mode."
  (when (eq audio-cpp-server-mode 'local)
    (cond
     ((and (audio-cpp-server-running-p)
           (audio-cpp--health-p))
      nil)
     ((audio-cpp-server-running-p)
      (audio-cpp--wait-for-server))
     ((audio-cpp--health-p)
      (message "audio-cpp: using the server already running at %s"
               (audio-cpp--base-url)))
     (t
      (audio-cpp--start-server)
      (audio-cpp--wait-for-server)))))

;;;###autoload
(defun audio-cpp-server-start ()
  "Start the configured local audio.cpp server and wait for /health."
  (interactive)
  (unless (eq audio-cpp-server-mode 'local)
    (user-error "Set `audio-cpp-server-mode' to `local' to manage a server"))
  (when (audio-cpp-server-running-p)
    (user-error "An audio.cpp server is already running"))
  (if (audio-cpp--health-p)
      (message "audio-cpp: a server is already reachable at %s"
               (audio-cpp--base-url))
    (audio-cpp--start-server)
    (audio-cpp--wait-for-server)
    (message "audio-cpp: server ready at %s" (audio-cpp--base-url))))

;;;###autoload
(defun audio-cpp-server-stop ()
  "Stop the audio.cpp server started by Emacs."
  (interactive)
  (setq audio-cpp--model-mode-cache nil audio-cpp--model-mode-expirations nil)
  (if (audio-cpp-server-running-p)
      (progn
        (delete-process audio-cpp--server-process)
        (remove-hook 'kill-emacs-hook #'audio-cpp--stop-owned-server)
        (setq audio-cpp--server-process nil
              audio-cpp--server-owned nil)
        (message "audio-cpp: server stopped"))
    (message "audio-cpp: no server started by Emacs is running")))

(defun audio-cpp--stop-owned-server ()
  "Stop the server on Emacs exit if this package started it."
  (when (and audio-cpp--server-owned
             (audio-cpp-server-running-p))
    (delete-process audio-cpp--server-process)))

;;; Recording and transcription

(defun audio-cpp--record-command (output-file)
  "Return the capture or conversion command writing OUTPUT-FILE."
  (if audio-cpp--input-file
      (audio-cpp--ffmpeg-record-command output-file)
    (pcase audio-cpp-recording-backend
      ('ffmpeg (audio-cpp--ffmpeg-record-command output-file))
      ('miniaudio
       (audio-cpp--miniaudio-command audio-cpp-sample-rate audio-cpp-channels
                                     audio-cpp-recording-timeout output-file))
      (_ (user-error "Unknown recording backend: %S" audio-cpp-recording-backend)))))

(defun audio-cpp--ffmpeg-record-command (output-file)
  "Return the FFmpeg command that writes audio to OUTPUT-FILE."
  (unless (audio-cpp--server-executable-p audio-cpp-ffmpeg-program)
    (user-error "Needs FFmpeg to record or convert audio"))
  (let ((input (or audio-cpp--input-file audio-cpp-input-device)))
    (unless input
      (user-error "Set `audio-cpp-input-device' to a microphone device"))
    (unless (or audio-cpp--input-file audio-cpp-input-format)
      (user-error "Set `audio-cpp-input-format' for microphone recording"))
    `(,audio-cpp-ffmpeg-program
      "-hide_banner" "-loglevel" "error" "-nostdin"
      ,@(unless audio-cpp--input-file
          (list "-f" audio-cpp-input-format))
      ,@audio-cpp-ffmpeg-input-args
      "-i" ,input
      ,@(when (and (not audio-cpp--input-file)
                   audio-cpp-recording-timeout)
          (list "-t" (number-to-string audio-cpp-recording-timeout)))
      "-ar" ,(number-to-string audio-cpp-sample-rate)
      "-ac" ,(number-to-string audio-cpp-channels)
      "-y" ,output-file)))

(defun audio-cpp--ffmpeg-error-message (fallback)
  "Return FALLBACK plus the last FFmpeg error output, if any."
  (let ((details (audio-cpp--buffer-string-safe
                  audio-cpp--ffmpeg-log-buffer-name)))
    (if (and (stringp details)
             (not (string-empty-p (string-trim details))))
        (concat fallback ": " (string-trim details))
      fallback)))

(defun audio-cpp--record-audio ()
  "Record audio (or convert a media file) and then transcribe it."
  (condition-case err
      (progn
        (when audio-cpp-insert-text-at-point
	  (with-current-buffer audio-cpp--point-buffer
	    (setq audio-cpp--marker (point-marker))))
	(let ((temp-file (audio-cpp--prepare-temp-file)))
          (if audio-cpp--input-file
              (message "audio-cpp: preparing media file")
            (message "audio-cpp: recording audio")
            (audio-cpp--setup-mode-line :show 'recording))
          (if (and audio-cpp--input-file
                   (string= (expand-file-name audio-cpp--input-file)
                            (expand-file-name temp-file)))
              (audio-cpp--transcribe-audio)
            (let ((errors (get-buffer-create audio-cpp--ffmpeg-log-buffer-name)))
              (with-current-buffer errors (erase-buffer))
              (setq audio-cpp--recording-process
                    (make-process
                     :name "audio-cpp-record"
                     :command (audio-cpp--record-command temp-file)
                     :connection-type 'pipe
                     :buffer nil
                     :stderr errors
                     :coding 'binary
                     :noquery t
                     :sentinel
                     (lambda (_process event)
                       (audio-cpp--setup-mode-line :hide 'recording)
                       (audio-cpp--hide-recording-overlay)
                       (cond
			((or (string= event "finished\n")
                             (string= event "terminated\n")
                             ;; FFmpeg exits with 255 when its input is terminated.
                             (string= event "exited abnormally with code 255\n"))
			 (when (file-exists-p temp-file)
                           (condition-case nil
                               (set-file-modes temp-file #o600 'nofollow)
                             (file-error nil)))
			 (condition-case err
                             (audio-cpp--transcribe-audio)
                           (error
                            (audio-cpp--report-failure
                             "%s" (error-message-string err))
                            (audio-cpp--cleanup-transcription))))
			((string-match-p "exited abnormally with code [0-9]+\n"
					 event)
			 (if audio-cpp--input-file
                             (audio-cpp--report-failure
                              "%s" (audio-cpp--ffmpeg-error-message
                                    "FFmpeg could not convert the media file"))
                           (audio-cpp--report-failure
                            "%s" (audio-cpp--ffmpeg-error-message
                                  "Could not record audio")))
			 (audio-cpp--cleanup-transcription))
			((string-match-p "\\(?:killed\\|interrupt\\)" event)
			 (audio-cpp--cleanup-transcription)
			 (message "audio-cpp: recording cancelled"))))))
              (unless audio-cpp--input-file
		(audio-cpp--show-recording-overlay))))))
    ((error quit)
     (audio-cpp--cleanup-transcription)
     (signal (car err) (cdr err)))))

(defun audio-cpp--transcription-fields (file &optional stream)
  "Return multipart fields for transcribing FILE.

When STREAM is non-nil add `stream=true'."
  (append
   (list (cons "model" (audio-cpp--model-id))
         (cons "file" (audio-cpp--quote-curl-file file)))
   (when (audio-cpp--language-field)
     (list (cons "language" (audio-cpp--language-field))))
   (when (and (stringp audio-cpp-prompt)
              (not (string-empty-p audio-cpp-prompt)))
     (list (cons "prompt" audio-cpp-prompt)))
   (when stream
     (list (cons "stream" "true")))))

(defun audio-cpp--transcription-command
    (file &optional details stream request)
  "Return the curl command that transcribes FILE.

Use the detailed endpoint when DETAILS is non-nil and request SSE
output when STREAM is non-nil.  REQUEST marks auth files as request-owned."
  (let* ((url (audio-cpp--api-url (if details
                                      "transcriptions/details"
                                    "transcriptions")))
         ;; Resolve model paths before creating any request auth resource;
         ;; discovery can itself make an authenticated request.
         (fields (audio-cpp--transcription-fields file stream))
         (form-args
          (cl-mapcan
           (lambda (field)
             (let ((name (car field))
                   (value (cdr field)))
               (if (and (string= name "file")
                        (string-prefix-p "@" value))
                   (list "-F" (concat name "=" value))
                 (list "--form-string" (concat name "=" value)))))
           fields))
         (auth-args (audio-cpp--auth-headers request)))
    (append
     (list audio-cpp-curl-program
           "--silent" "--show-error" "--fail-with-body")
     (when stream (list "--no-buffer"))
     (list "-X" "POST")
     auth-args
     form-args
     (list url))))

(defun audio-cpp--transcription-sentinel (_process event &optional auth-file)
  "Handle EVENT at the end of a transcription process.
AUTH-FILE is the curl config owned by this request."
  (unwind-protect
      (cond
       ((string= event "finished\n")
        (condition-case err
            (audio-cpp--finish-transcription)
          (error
           (audio-cpp--report-failure "%s" (error-message-string err)))))
       ((string-match-p "exited abnormally with code" event)
        (audio-cpp--report-failure "%s" (audio-cpp--process-failure-message)))
       ((string-match-p "\\(?:killed\\|terminated\\|interrupt\\)" event)
        (message "audio-cpp: transcription cancelled")))
    (audio-cpp--cleanup-transcription auth-file)))

(defun audio-cpp--finish-transcription ()
  "Parse the server response and deliver it."
  (let* ((raw (or (audio-cpp--buffer-string-safe audio-cpp--stdout-buffer-name)
                  ""))
         (result (if audio-cpp--stream-request
                     (audio-cpp--parse-sse-result raw)
                   (audio-cpp--parse-transcription-response raw))))
    (audio-cpp--deliver-result result)
    (unless audio-cpp--last-error
      (message "audio-cpp: transcription finished"))))

(defun audio-cpp--transcribe-audio ()
  "Send the recorded file to the audio.cpp server."
  (when (and audio-cpp--details-request audio-cpp--stream-request)
    (user-error "The details endpoint does not support streaming"))
  (when (and (eq audio-cpp-server-mode 'openai)
             audio-cpp--details-request)
    (user-error "The details endpoint is specific to audio.cpp"))
  (when (eq audio-cpp-server-mode 'local)
    (audio-cpp--ensure-server))
  (message "audio-cpp: transcribing%s"
           (if audio-cpp--stream-request " (streaming)" ""))
  (audio-cpp--setup-mode-line :show 'transcribing)
  (let* ((stdout (get-buffer-create audio-cpp--stdout-buffer-name))
         (stderr (get-buffer-create audio-cpp--stderr-buffer-name)))
    (with-current-buffer stdout (erase-buffer))
    (with-current-buffer stderr (erase-buffer))
    (let* ((command
            (audio-cpp--transcription-command
             (audio-cpp--active-temp-file)
             audio-cpp--details-request
             audio-cpp--stream-request t))
           (auth-file (cadr (member "--config" command))))
      (condition-case err
          (setq audio-cpp--transcribing-process
                (make-process
                 :name "audio-cpp-transcription"
                 :command command
                 :connection-type 'pipe
                 :buffer stdout
                 :stderr stderr
                 :coding 'utf-8
                 :noquery t
                 :sentinel
                 (lambda (process event)
                   (audio-cpp--transcription-sentinel
                    process event auth-file))))
        (error
         (audio-cpp--cleanup-transcription auth-file)
         (signal (car err) (cdr err)))))))

;;; Delivering results

(defun audio-cpp--sanitize-terminal-text (text)
  "Strip terminal control characters from TEXT and handle its line breaks."
  (let* ((text (replace-regexp-in-string "\r\n?" "\n" (or text "")))
         (text (if (eq audio-cpp-terminal-newline-policy 'space)
                   (subst-char-in-string ?\n ?\s text)
                 text)))
    (replace-regexp-in-string "[\000-\010\013-\037\177-\237]" "" text)))

(defun audio-cpp--insert-text (text)
  "Insert TEXT according to the current major mode."
  (let ((mode major-mode))
    (cond
     ((eq mode 'ghostel-mode)
      (when (fboundp 'ghostel-send-string)
        (ghostel-send-string (audio-cpp--sanitize-terminal-text text))))
     ((eq mode 'vterm-mode)
      (when (fboundp 'vterm-send-string)
        (vterm-send-string (audio-cpp--sanitize-terminal-text text))))
     ((eq mode 'eat-mode)
      (when (and (fboundp 'eat-term-send-string) (boundp 'eat-terminal))
        (eat-term-send-string eat-terminal
                              (audio-cpp--sanitize-terminal-text text))))
     ((eq mode 'exwm-mode)
      (when (fboundp 'exwm-input--fake-key)
        (kill-new text)
        (exwm-input--fake-key ?\C-v)
        (setq kill-ring (cdr kill-ring)
              kill-ring-yank-pointer kill-ring)))
     (t (insert text)))))

(defun audio-cpp--show-transcript-buffer (text)
  "Put TEXT in a separate transcription buffer."
  (with-current-buffer
      (get-buffer-create (funcall audio-cpp-transcription-buffer-name-function))
    (erase-buffer)
    (insert text)
    (goto-char (point-min))
    (when audio-cpp-display-transcription-buffer
      (display-buffer (current-buffer))
      (visual-line-mode))
    (run-hooks 'audio-cpp-after-insert-hook)))

(defun audio-cpp--insert-result (text)
  "Insert TEXT at the original point, or show it in a buffer."
  (let ((marker-buffer (and (markerp audio-cpp--marker)
                            (marker-buffer audio-cpp--marker))))
    (if (and audio-cpp-insert-text-at-point
             marker-buffer
             (buffer-live-p marker-buffer))
        (with-current-buffer marker-buffer
          (let (end)
            (save-excursion
              (goto-char audio-cpp--marker)
              (audio-cpp--insert-text text)
              (setq end (point)))
            (pcase audio-cpp-return-cursor
              ((or 'start 't)
               (goto-char audio-cpp--marker))
              ('end
               (goto-char end)))
            (run-hooks 'audio-cpp-after-insert-hook)))
      (audio-cpp--show-transcript-buffer text))))

(defun audio-cpp--dictation-buffer-p ()
  "Return non-nil when normal dictation editing works in this buffer."
  (not (memq major-mode '(ghostel-mode vterm-mode eat-mode exwm-mode))))

(defun audio-cpp--insert-dictation-result (text)
  "Insert TEXT as dictation at the original marker.
Handle spoken commands, corrections, structure and cursor placement."
  (let* ((marker-buffer (and (markerp audio-cpp--marker)
                             (marker-buffer audio-cpp--marker)))
         (buffer (or (and (buffer-live-p marker-buffer) marker-buffer)
                     (and (buffer-live-p audio-cpp--point-buffer)
                          audio-cpp--point-buffer))))
    (cond
     ((and audio-cpp-insert-text-at-point buffer
           (buffer-live-p buffer)
           (with-current-buffer buffer (audio-cpp--dictation-buffer-p)))
      (with-current-buffer buffer
        (goto-char (if (and marker-buffer
                            (eq marker-buffer buffer)
                            (marker-position audio-cpp--marker))
                       audio-cpp--marker
                     (point)))
        (let ((beg (point))
              end)
          (setq end (audio-cpp-insert-dictation text))
          (set-marker audio-cpp--marker (point))
          (pcase audio-cpp-return-cursor
            ((or 'start 't) (goto-char beg))
            ('end (goto-char end)))
          (run-hooks 'audio-cpp-after-insert-hook))))
     (audio-cpp-insert-text-at-point
      (audio-cpp--insert-result (audio-cpp-apply-corrections text)))
     (t
      (audio-cpp--show-transcript-buffer
       (audio-cpp-apply-corrections text))))))

(defun audio-cpp--run-command-result (text)
  "Run TEXT as a voice command in the original buffer."
  (let* ((marker-buffer (and (markerp audio-cpp--marker)
                             (marker-buffer audio-cpp--marker)))
         (buffer (or (and (buffer-live-p marker-buffer) marker-buffer)
                     (and (buffer-live-p audio-cpp--point-buffer)
                          audio-cpp--point-buffer))))
    (unless (buffer-live-p buffer)
      (user-error "The buffer for this command is gone"))
    (with-current-buffer buffer
      (when (and (eq marker-buffer buffer)
                 (marker-position audio-cpp--marker))
        (goto-char audio-cpp--marker))
      (unless (audio-cpp-run-command-text text)
        (message "audio-cpp: not a command: %s" text))
      (set-marker audio-cpp--marker (point))
      (run-hooks 'audio-cpp-after-insert-hook))))

(defun audio-cpp--process-text (text)
  "Run post-processing hooks on TEXT and return the edited string."
  (with-temp-buffer
    (insert text)
    (run-hook-wrapped
     'audio-cpp-after-transcription-hook
     (lambda (function)
       (save-excursion
         (goto-char (point-min))
         (funcall function))
       nil))
    (buffer-string)))

(defun audio-cpp--deliver-text (text)
  "Run the post-processing hooks on TEXT and insert or run the result."
  (setq text (audio-cpp--process-text text))
  (unless (string-empty-p text)
    (if audio-cpp--command-request
        (audio-cpp--run-command-result text)
      (audio-cpp--insert-dictation-result text))))

(defun audio-cpp--deliver-result (result)
  "Store RESULT and deliver its text and details."
  (setq audio-cpp--last-result result)
  (let ((text (audio-cpp--result-text result)))
    (cond
     ((not (string-empty-p text))
      (audio-cpp--deliver-text text))
     ((audio-cpp--result-has-details-p result)
      (audio-cpp--display-result result)
      (message "audio-cpp: no text, but detailed output is available"))
     (t
      (audio-cpp--report-failure "Server returned an empty transcript")))))

(defun audio-cpp--cleanup-transcription (&optional auth-file)
  "Clean up after transcription finishes or is cancelled.
Delete only this request's AUTH-FILE, when supplied."
  (audio-cpp--hide-recording-overlay)
  (when auth-file
    (audio-cpp--cleanup-auth-config auth-file))
  (when (and audio-cpp--session-temp-owned
             (stringp audio-cpp--session-temp-file)
             (file-exists-p audio-cpp--session-temp-file))
    (audio-cpp--delete-temp-file audio-cpp--session-temp-file))
  (when (markerp audio-cpp--marker)
    (set-marker audio-cpp--marker nil))
  (setq audio-cpp--point-buffer nil
        audio-cpp--input-file nil
        audio-cpp--session-temp-file nil
        audio-cpp--session-temp-owned nil
        audio-cpp--details-request nil
        audio-cpp--stream-request nil
        audio-cpp--command-request nil)
  ;; Keep the output buffers after a failure so the raw server response and
  ;; curl diagnostics remain inspectable.
  (unless audio-cpp--last-error
    (dolist (name (list audio-cpp--stdout-buffer-name
                        audio-cpp--stderr-buffer-name))
      (when (get-buffer name)
        (kill-buffer name))))
  (audio-cpp--setup-mode-line :hide 'recording)
  (audio-cpp--setup-mode-line :hide 'transcribing))

(defun audio-cpp--read-media-file ()
  "Prompt for a readable media file."
  (let ((file (expand-file-name (read-file-name "Media file: " nil nil t))))
    (unless (file-readable-p file)
      (user-error "Media file does not exist or isn't readable"))
    file))

(defun audio-cpp--arg-file (arg)
  "Return the media file described by prefix ARG."
  (pcase arg
    ('nil nil)
    ('(4) (audio-cpp--read-media-file))
    ((pred stringp)
     (let ((file (expand-file-name arg)))
       (unless (file-readable-p file)
         (user-error "Media file does not exist or isn't readable"))
       file))
    (_ nil)))

(defun audio-cpp--validate-transcription-settings (details)
  "Validate settings for a transcription request with DETAILS."
  (unless (audio-cpp--server-executable-p audio-cpp-curl-program)
    (user-error "Can't find `%s'; set `audio-cpp-curl-program'"
                audio-cpp-curl-program))
  (audio-cpp--model-id)
  (when (and (eq audio-cpp-server-mode 'openai)
             (not (and (stringp audio-cpp-api-key)
                       (not (string-empty-p audio-cpp-api-key)))))
    (user-error "Set `audio-cpp-api-key' for `openai' server mode"))
  (when (and details audio-cpp-stream)
    (user-error "Set `audio-cpp-stream' to nil to use the details endpoint"))
  (when (and details (eq audio-cpp-server-mode 'openai))
    (user-error "The details endpoint is specific to audio.cpp"))
  (when (and audio-cpp-stream (eq audio-cpp-server-mode 'openai))
    (user-error "Streaming transcription is specific to audio.cpp")))

(defun audio-cpp--handle-active-session ()
  "Stop or cancel an active recording, live session, or transcription.

Return non-nil when an active session was handled, so the caller must
not start a new request."
  (cond
   ((process-live-p audio-cpp--transcribing-process)
    (when (yes-or-no-p "A transcription is already running, kill it?")
      (kill-process audio-cpp--transcribing-process))
    t)
   ((process-live-p audio-cpp--recording-process)
    (interrupt-process audio-cpp--recording-process)
    t)
   ((process-live-p audio-cpp--live-process)
    (audio-cpp--stop-live)
    t)
   (t nil)))

(defun audio-cpp--start-session (file details &optional command)
  "Start a transcription session for FILE with DETAILS.
When COMMAND is non-nil, treat the transcription as a voice command."
  (audio-cpp--validate-transcription-settings details)
  (cond
   ((process-live-p audio-cpp--live-process)
    (user-error "Stop live transcription before starting a new request"))
   ((process-live-p audio-cpp--recording-process)
    (user-error "A recording is already in progress"))
   ((process-live-p audio-cpp--transcribing-process)
    (user-error "A transcription is already running")))
  (condition-case err
      (progn
	(audio-cpp--hide-recording-overlay)
	;; Do not let a previous failed request's output leak into this one.
	(dolist (name (list audio-cpp--stdout-buffer-name
			    audio-cpp--stderr-buffer-name))
	  (when (get-buffer name)
	    (with-current-buffer (get-buffer name)
              (erase-buffer))))
	(setq audio-cpp--point-buffer (current-buffer)
              audio-cpp--input-file (and file (expand-file-name file)))
	(run-hooks 'audio-cpp-before-transcription-hook)
	(when (eq audio-cpp-server-mode 'local)
	  (audio-cpp--ensure-server))
	(setq audio-cpp--details-request details
              audio-cpp--stream-request (and audio-cpp-stream t)
              audio-cpp--command-request command
              audio-cpp--last-error nil)
	(audio-cpp--record-audio))
    ((error quit)
     (audio-cpp--cleanup-transcription)
     (signal (car err) (cdr err)))))

;;;###autoload
(defun audio-cpp-run (&optional arg)
  "Record audio and transcribe it with audio.cpp.

With prefix ARG, transcribe a media file instead of recording.  This
DWIM command stops an active recording, cancels a running
transcription, or stops live capture when invoked again.

When the selected model is configured for streaming and
`audio-cpp-dictation-streaming' is non-nil, dictation uses the live
endpoint and words appear while you speak.  The model id is taken from
`audio-cpp-model'.  Use `audio-cpp-select-model' to pick one from the
server."
  (interactive "P")
  (unless (audio-cpp--handle-active-session)
    (let ((file (audio-cpp--arg-file arg)))
      (if (and (null file)
               (not audio-cpp-details)
               audio-cpp-dictation-streaming
               (condition-case nil (audio-cpp--streaming-model-p) (error nil)))
          (audio-cpp--start-live)
        (audio-cpp--start-session file audio-cpp-details)))))

;;;###autoload
(defun audio-cpp-file ()
  "Transcribe a media file with audio.cpp."
  (interactive)
  (audio-cpp-run '(4)))

(defun audio-cpp-run-details (&optional arg)
  "Transcribe with the detailed audio.cpp endpoint.

Works like `audio-cpp-run': record audio by default, or use prefix ARG
to choose a media file.  The result is available afterwards through
`audio-cpp-show-last-result'."
  (unless (audio-cpp--handle-active-session)
    (audio-cpp--start-session (audio-cpp--arg-file arg) t)))

(defun audio-cpp-file-details ()
  "Transcribe a media file using the detailed endpoint."
  (audio-cpp-run-details '(4)))

;;;###autoload
(defun audio-cpp-run-command (&optional arg)
  "Record a voice command and run it.
With prefix ARG, read a media file containing the command instead."
  (interactive "P")
  (unless (audio-cpp--handle-active-session)
    (audio-cpp--start-session (audio-cpp--arg-file arg) nil t)))

(defun audio-cpp--recording-p ()
  "Return non-nil when either live or file recording is active."
  (or (process-live-p audio-cpp--live-process)
      (process-live-p audio-cpp--recording-process)))

(defun audio-cpp--toggle-recording (mode)
  "Toggle recording for MODE, either `dictate' or `command'."
  (cond
   ((process-live-p audio-cpp--live-process)
    (audio-cpp--stop-live))
   ((process-live-p audio-cpp--recording-process)
    (interrupt-process audio-cpp--recording-process))
   ((process-live-p audio-cpp--transcribing-process)
    (message "audio-cpp: still transcribing"))
   ((eq mode 'command)
    (audio-cpp--start-session nil nil t))
   ((and audio-cpp-dictation-streaming
         (condition-case nil (audio-cpp--streaming-model-p) (error nil)))
    (audio-cpp--start-live))
   (t
    (audio-cpp--start-session nil nil))))

(defun audio-cpp-dictate ()
  "Start or stop dictation; held down, dictate until released."
  (audio-cpp--voice-key 'dictate))

(defun audio-cpp-command ()
  "Start or stop a voice command; held down, command until released."
  (audio-cpp--voice-key 'command))

;;; Live transcription

(defun audio-cpp--live-url ()
  "Return the live transcription URL with its query parameters."
  (let ((params
         (append
          (list (cons "model" (audio-cpp--model-id))
                (cons "sample_rate" (number-to-string audio-cpp-sample-rate))
                (cons "channels" (number-to-string audio-cpp-channels))
                (cons "sample_format" "s16le"))
          (when (audio-cpp--language-field)
            (list (cons "language" (audio-cpp--language-field))))
          (when (and (stringp audio-cpp-prompt)
                     (not (string-empty-p audio-cpp-prompt)))
            (list (cons "prompt" audio-cpp-prompt))))))
    (dolist (pair audio-cpp-live-query-params)
      (let ((existing (assoc-string (car pair) params)))
        (if existing
            (setcdr existing (format "%s" (cdr pair)))
          (setq params (append params
                               (list (cons (car pair)
                                           (format "%s" (cdr pair)))))))))
    (concat (audio-cpp--api-url "transcriptions/live")
            "?"
            (mapconcat (lambda (pair)
                         (concat (url-hexify-string (car pair))
                                 "="
                                 (url-hexify-string (cdr pair))))
                       params "&"))))

(defun audio-cpp--live-command (&optional request)
  "Return the curl command for live transcription.
REQUEST marks auth files as request-owned."
  (let* ((url (audio-cpp--live-url))
         (auth-args (audio-cpp--auth-headers request)))
    (append
     (list audio-cpp-curl-program
           "--silent" "--show-error" "--fail-with-body" "--no-buffer"
           "-X" "POST"
           "-H" "Expect:"
           "-T" "-")
     auth-args
     (list url))))

(defun audio-cpp--live-capture-command ()
  "Return the command that streams raw PCM to stdout."
  (if audio-cpp--input-file
      (audio-cpp--live-ffmpeg-command)
    (pcase audio-cpp-recording-backend
      ('ffmpeg (audio-cpp--live-ffmpeg-command))
      ('miniaudio
       (audio-cpp--miniaudio-command audio-cpp-sample-rate audio-cpp-channels
                                     audio-cpp-recording-timeout))
      (_ (user-error "Unknown recording backend: %S" audio-cpp-recording-backend)))))

(defun audio-cpp--live-ffmpeg-command ()
  "Return the FFmpeg command that streams raw PCM to stdout."
  (unless (audio-cpp--server-executable-p audio-cpp-ffmpeg-program)
    (user-error "Needs FFmpeg to record audio"))
  (let ((input (or audio-cpp--input-file audio-cpp-input-device)))
    (unless input
      (user-error "Set `audio-cpp-input-device' to a microphone device"))
    (unless (or audio-cpp--input-file audio-cpp-input-format)
      (user-error "Set `audio-cpp-input-format' for microphone recording"))
    `(,audio-cpp-ffmpeg-program
      "-hide_banner" "-loglevel" "error" "-nostdin"
      ,@(unless audio-cpp--input-file
          (list "-f" audio-cpp-input-format))
      ,@audio-cpp-ffmpeg-input-args
      "-i" ,input
      ,@(when (and (not audio-cpp--input-file)
                   audio-cpp-recording-timeout)
          (list "-t" (number-to-string audio-cpp-recording-timeout)))
      "-ar" ,(number-to-string audio-cpp-sample-rate)
      "-ac" ,(number-to-string audio-cpp-channels)
      "-f" "s16le" "-")))

(defun audio-cpp--live-hide-provisional ()
  "Remove the live provisional overlay and its settle timer."
  (when (overlayp audio-cpp--live-overlay)
    (delete-overlay audio-cpp--live-overlay))
  (setq audio-cpp--live-overlay nil)
  (when (timerp audio-cpp--live-settle-timer)
    (cancel-timer audio-cpp--live-settle-timer))
  (setq audio-cpp--live-settle-timer nil))

(defun audio-cpp--live-provisional-face (text)
  "Return the face for provisional TEXT."
  (if (and audio-cpp-wake-word-commands
           (string-match-p
            (concat "\\`\\s-*" (audio-cpp--wake-regexp)) text))
      'audio-cpp-provisional-command
    'audio-cpp-provisional))

(defun audio-cpp--live-show-provisional ()
  "Show `audio-cpp--live-provisional' at the insertion marker."
  (let ((buffer (and (markerp audio-cpp--marker)
                     (marker-buffer audio-cpp--marker))))
    (when (and audio-cpp-live-inline
               audio-cpp-insert-text-at-point
               (buffer-live-p buffer)
               (marker-position audio-cpp--marker))
      (with-current-buffer buffer
        (let ((position (marker-position audio-cpp--marker))
              (text audio-cpp--live-provisional))
          (if (string-empty-p text)
              (progn
                (audio-cpp--live-hide-provisional)
                (when (process-live-p audio-cpp--live-input-process)
                  (audio-cpp--show-recording-overlay)))
            (audio-cpp--hide-recording-overlay)
            (unless (overlayp audio-cpp--live-overlay)
              (setq audio-cpp--live-overlay
                    (make-overlay position position buffer t t)))
            (move-overlay audio-cpp--live-overlay position position buffer)
            (let* ((face (audio-cpp--live-provisional-face text))
                   (command (eq face 'audio-cpp-provisional-command))
                   (icon (cond
                          (command "▶ ")
                          (audio-cpp-recording-indicator
                           (concat audio-cpp-recording-indicator " "))
                          (t ""))))
              (overlay-put
               audio-cpp--live-overlay 'before-string
               (concat (propertize icon 'face face)
                       (propertize text 'face face))))))))))

(defun audio-cpp--live-commit-provisional ()
  "Commit provisional live text into the target buffer."
  (let ((text audio-cpp--live-provisional)
        command-p)
    (when (and audio-cpp-live-inline
               (not (string-empty-p text))
               audio-cpp-insert-text-at-point
               (markerp audio-cpp--marker)
               (buffer-live-p (marker-buffer audio-cpp--marker)))
      (with-current-buffer (marker-buffer audio-cpp--marker)
        (goto-char audio-cpp--marker)
        (unless (and (markerp audio-cpp--live-commit-start)
                     (marker-buffer audio-cpp--live-commit-start))
          (when (markerp audio-cpp--live-commit-start)
            (set-marker audio-cpp--live-commit-start nil))
          (setq audio-cpp--live-commit-start (copy-marker (point))))
        (let* ((processed (audio-cpp--process-text text))
               (pieces (audio-cpp--split-wake
                        (audio-cpp-apply-corrections processed))))
          (setq command-p
                (cl-some (lambda (piece) (eq (car piece) 'command)) pieces))
          (unless (string-empty-p processed)
            (audio-cpp-insert-dictation processed)
            (run-hooks 'audio-cpp-after-insert-hook))
          (when command-p
            (when (markerp audio-cpp--live-commit-start)
              (set-marker audio-cpp--live-commit-start nil))
            (setq audio-cpp--live-commit-start nil)))
        (set-marker audio-cpp--marker (point))
        (setq audio-cpp--live-inline-inserted t)))
    (when (not (string-empty-p text))
      (setq audio-cpp--live-raw-committed
            (concat audio-cpp--live-raw-committed text)))
    (when command-p
      (when (markerp audio-cpp--live-command-boundary)
        (set-marker audio-cpp--live-command-boundary nil))
      (setq audio-cpp--live-command-boundary
            (copy-marker audio-cpp--marker)
            audio-cpp--live-command-offset
            (length audio-cpp--live-raw-committed)))
    (setq audio-cpp--live-provisional "")
    (audio-cpp--live-hide-provisional)
    (audio-cpp--live-show-provisional)))

(defun audio-cpp--live-schedule-settle ()
  "Commit live provisional text after `audio-cpp-live-settle-delay'."
  (when (timerp audio-cpp--live-settle-timer)
    (cancel-timer audio-cpp--live-settle-timer))
  (when (and audio-cpp-live-inline
             (not (string-empty-p audio-cpp--live-provisional)))
    (setq audio-cpp--live-settle-timer
          (run-at-time audio-cpp-live-settle-delay nil
                       (lambda ()
                         (setq audio-cpp--live-settle-timer nil)
                         (audio-cpp--live-commit-provisional))))))

(defun audio-cpp-live-flush ()
  "Commit any provisional live text immediately.
This is used before a key pressed during streaming dictation."
  (when (process-live-p audio-cpp--live-process)
    (audio-cpp--live-commit-provisional)))

(defun audio-cpp--live-note-delta (text)
  "Add live delta TEXT to the provisional transcription."
  (setq audio-cpp--live-provisional
        (concat audio-cpp--live-provisional (or text "")))
  (audio-cpp--live-show-provisional)
  (audio-cpp--live-schedule-settle))

(defun audio-cpp--live-note-done (full)
  "Handle the final live text FULL."
  (setq full (or full audio-cpp--live-text ""))
  (setq audio-cpp--live-text full)
  (let ((committed audio-cpp--live-raw-committed))
    (cond
     ((string-prefix-p committed full)
      (setq audio-cpp--live-provisional (substring full (length committed)))
      (audio-cpp--live-commit-provisional))
     ((and (markerp audio-cpp--live-command-boundary)
           (marker-buffer audio-cpp--live-command-boundary)
           (markerp audio-cpp--marker)
           (eq (marker-buffer audio-cpp--live-command-boundary)
               (marker-buffer audio-cpp--marker))
           (integerp audio-cpp--live-command-offset))
      (with-current-buffer (marker-buffer audio-cpp--marker)
        (let ((boundary (marker-position audio-cpp--live-command-boundary))
              (end (marker-position audio-cpp--marker))
              (offset (min audio-cpp--live-command-offset (length full))))
          (when (and boundary end (<= boundary end))
            (delete-region boundary end)
            (set-marker audio-cpp--marker boundary)
            (setq audio-cpp--live-raw-committed (substring full 0 offset)
                  audio-cpp--live-provisional (substring full offset)))))
      (audio-cpp--live-commit-provisional))
     ((string-prefix-p full committed)
      (setq audio-cpp--live-provisional "")
      (audio-cpp--live-commit-provisional))
     ((and (not (string-empty-p committed))
           (markerp audio-cpp--live-commit-start)
           (marker-buffer audio-cpp--live-commit-start)
           (markerp audio-cpp--marker)
           (eq (marker-buffer audio-cpp--live-commit-start)
               (marker-buffer audio-cpp--marker)))
      (with-current-buffer (marker-buffer audio-cpp--marker)
        (let ((start (marker-position audio-cpp--live-commit-start))
              (end (marker-position audio-cpp--marker)))
          (when (and start end (<= start end))
            (delete-region start end)
            (set-marker audio-cpp--marker start))))
      (setq audio-cpp--live-raw-committed ""
            audio-cpp--live-provisional full)
      (audio-cpp--live-commit-provisional))
     (t
      (setq audio-cpp--live-provisional full)
      (audio-cpp--live-commit-provisional)))))

(defun audio-cpp--live-display ()
  "Update the live transcription buffer."
  (when (or (not audio-cpp-live-inline)
            (get-buffer audio-cpp-live-buffer-name))
    (let ((buffer (get-buffer-create audio-cpp-live-buffer-name)))
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (if (string-empty-p audio-cpp--live-text)
                      "Listening..."
                    audio-cpp--live-text))
          (when audio-cpp--live-partial
            (insert "\n\n[partial] " audio-cpp--live-partial))
          (goto-char (point-max))))
      (when (and audio-cpp-live-display-buffer
                 (not audio-cpp-live-inline)
                 (not audio-cpp--live-displayed))
        (setq audio-cpp--live-displayed t)
        (display-buffer buffer)))))

(defun audio-cpp--live-handle-event (event)
  "Update live state from EVENT."
  (let ((type (alist-get 'type event)))
    (cond
     ((equal type "transcript.text.delta")
      (audio-cpp--live-note-delta (or (alist-get 'delta event) ""))
      (audio-cpp--live-display))
     ((equal type "transcript.text.partial")
      (setq audio-cpp--live-partial (alist-get 'text event))
      (audio-cpp--live-display))
     ((equal type "transcript.text.done")
      (setq audio-cpp--live-partial nil)
      (if audio-cpp-live-inline
          (audio-cpp--live-note-done (alist-get 'text event))
        (setq audio-cpp--live-text (or (alist-get 'text event) "")))
      (audio-cpp--live-display))
     ((equal type "diarization.delta")
      (setq audio-cpp--live-turns
            (append audio-cpp--live-turns
                    (alist-get 'speaker_turns event))))
     ((equal type "diarization.done")
      (setq audio-cpp--live-turns (or (alist-get 'speaker_turns event)
                                      audio-cpp--live-turns)))
     ((equal type "error")
      (let* ((err (alist-get 'error event))
             (message-text
              (or (and (listp err) (alist-get 'message err))
                  (and (stringp err) err)
                  "unknown error")))
        (setq audio-cpp--last-error (format "Server error: %s" message-text))
        (message "audio-cpp: %s" audio-cpp--last-error))))))

(defun audio-cpp--live-handle-line (line)
  "Handle one SSE LINE from the live endpoint."
  (let ((trimmed (string-trim-left line)))
    (when (string-prefix-p "data:" trimmed)
      (let ((payload (string-trim (substring trimmed 5))))
        (unless (string= payload "[DONE]")
          (let ((event (condition-case nil
                           (audio-cpp--parse-json payload)
                         (error nil))))
            (when (listp event)
              (audio-cpp--live-handle-event event))))))))

(defun audio-cpp--live-filter (process chunk)
  "Accumulate SSE CHUNK from PROCESS, stopping capture if a handler fails."
  (condition-case err
      (let ((buffer (process-buffer process)))
        (unless (buffer-live-p buffer)
          (error "Live output buffer was killed"))
        (with-current-buffer buffer
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (insert chunk)))
        (setq audio-cpp--live-pending (concat audio-cpp--live-pending chunk))
        (let* ((lines (split-string audio-cpp--live-pending "\n"))
               (pending (car (last lines))))
          (setq audio-cpp--live-pending pending)
          (dolist (line (butlast lines))
            (audio-cpp--live-handle-line line))))
    ((error quit)
     (process-put process 'audio-cpp-filter-failed t)
     (audio-cpp--report-failure "Live transcription failed: %s" (error-message-string err))
     (audio-cpp--cleanup-live (process-get process 'audio-cpp-auth-file)))))

(defun audio-cpp--live-sentinel (process event &optional auth-file)
  "Finish PROCESS when its live transcription EVENT ends.
AUTH-FILE is the curl config owned by this live request."
  (unwind-protect
      (cond
       ((and (processp process) (process-get process 'audio-cpp-filter-failed)) nil)
       ((string= event "finished\n")
        (condition-case err
            (let* ((raw (or (audio-cpp--buffer-string-safe
                             audio-cpp--stdout-buffer-name)
                            ""))
                   (result (if (string-empty-p (string-trim raw))
                               (list (cons 'text audio-cpp--live-text))
                             (audio-cpp--parse-sse-result raw))))
              (if (and audio-cpp-live-inline
                       audio-cpp-insert-text-at-point
                       (markerp audio-cpp--marker)
                       (buffer-live-p (marker-buffer audio-cpp--marker)))
                  (progn
                    (setq audio-cpp--last-result result)
                    (audio-cpp--live-note-done
                     (audio-cpp--result-text result))
                    (message "audio-cpp: live transcription finished"))
                (audio-cpp--deliver-result result)))
          (error
           (unless audio-cpp--last-error
             (audio-cpp--report-failure "%s" (error-message-string err))))))
       ((string-match-p "\\(?:killed\\|terminated\\)" event)
        (message "audio-cpp: live transcription stopped"))
       ((string-match-p "exited abnormally with code" event)
        (audio-cpp--report-failure "%s" (audio-cpp--process-failure-message))))
    (audio-cpp--cleanup-live auth-file)))

(defun audio-cpp--live-input-sentinel (_process event)
  "Send EOF to curl on a normal EVENT, or report failure."
  (cond
   ((string= event "finished\n")
    (when audio-cpp-live-inline
      (audio-cpp--live-commit-provisional))
    (audio-cpp--hide-recording-overlay)
    (when (process-live-p audio-cpp--live-process)
      (condition-case nil
          (process-send-eof audio-cpp--live-process)
        (error nil))))
   ((string-match-p "exited abnormally with code" event)
    (audio-cpp--hide-recording-overlay)
    (when (process-live-p audio-cpp--live-process)
      (kill-process audio-cpp--live-process))
    (audio-cpp--report-failure
     "%s" (audio-cpp--ffmpeg-error-message
           "Audio capture stopped while streaming")))))

(defun audio-cpp--cleanup-live (&optional auth-file)
  "Clean up live transcription processes and buffers.
Delete only this request's AUTH-FILE, when supplied."
  (audio-cpp--live-hide-provisional)
  (audio-cpp--hide-recording-overlay)
  (when auth-file
    (audio-cpp--cleanup-auth-config auth-file))
  (when (process-live-p audio-cpp--live-input-process)
    (delete-process audio-cpp--live-input-process))
  (when (process-live-p audio-cpp--live-process)
    (delete-process audio-cpp--live-process))
  (when (markerp audio-cpp--live-commit-start)
    (set-marker audio-cpp--live-commit-start nil))
  (when (markerp audio-cpp--live-command-boundary)
    (set-marker audio-cpp--live-command-boundary nil))
  (setq audio-cpp--live-process nil
        audio-cpp--live-input-process nil
        audio-cpp--live-pending ""
        audio-cpp--live-text ""
        audio-cpp--live-partial nil
        audio-cpp--live-turns nil
        audio-cpp--live-displayed nil
        audio-cpp--live-provisional ""
        audio-cpp--live-raw-committed ""
        audio-cpp--live-inline-inserted nil
        audio-cpp--live-commit-start nil
        audio-cpp--live-command-boundary nil
        audio-cpp--live-command-offset 0
        audio-cpp--command-request nil
        audio-cpp--input-file nil
        audio-cpp--point-buffer nil)
  (when (markerp audio-cpp--marker)
    (set-marker audio-cpp--marker nil))
  ;; Preserve diagnostics after a failure, matching
  ;; `audio-cpp--cleanup-transcription'.
  (unless audio-cpp--last-error
    (when (get-buffer audio-cpp-live-buffer-name)
      (kill-buffer audio-cpp-live-buffer-name))
    (dolist (name (list audio-cpp--stdout-buffer-name
                        audio-cpp--stderr-buffer-name))
      (when (get-buffer name)
        (kill-buffer name))))
  (audio-cpp--setup-mode-line :hide 'recording))

(defun audio-cpp--stop-live ()
  "Stop capture and let the server finish, or cancel a repeated stop."
  (let ((curl audio-cpp--live-process)
        (input audio-cpp--live-input-process))
    (when audio-cpp-live-inline
      (audio-cpp--live-commit-provisional))
    (audio-cpp--hide-recording-overlay)
    (cond
     ((and (process-live-p input)
           (eq (process-get input 'audio-cpp-capture-backend) 'miniaudio))
      (if (process-get input 'audio-cpp-stop-requested)
          (when (or noninteractive
                    (yes-or-no-p "Audio capture is still draining; cancel it?"))
            (delete-process input)
            (when (process-live-p curl) (kill-process curl))
            (message "audio-cpp: live transcription cancelled"))
        (process-put input 'audio-cpp-stop-requested t)
        (interrupt-process input)
        (message "audio-cpp: stopping live transcription")))
     ((process-live-p input)
      (delete-process input)
      (when (process-live-p curl)
        (condition-case nil (process-send-eof curl) (error nil)))
      (message "audio-cpp: stopping live transcription"))
     ((process-live-p curl)
      (when (or noninteractive
                (yes-or-no-p "Live transcription is still running, kill it?"))
        (kill-process curl))))))

(defun audio-cpp--send-live-input (process chunk)
  "Send PCM CHUNK to live PROCESS, tolerating a concurrent process exit."
  (when (process-live-p process)
    (condition-case err
        (process-send-string process chunk)
      (error
       ;; Emacs signals an ordinary error if the process exits during send.
       ;; Re-signal any error while it is still running to avoid losing audio.
       (when (process-live-p process)
         (signal (car err) (cdr err)))))))

(defun audio-cpp--start-live ()
  "Start streaming microphone audio to the live transcription endpoint."
  (when (eq audio-cpp-server-mode 'openai)
    (user-error "Live transcription is specific to audio.cpp"))
  (when (or (process-live-p audio-cpp--transcribing-process)
            (process-live-p audio-cpp--recording-process))
    (user-error "Finish the current recording/transcription first"))
  (unless (audio-cpp--server-executable-p audio-cpp-curl-program)
    (user-error "Can't find `%s'; set `audio-cpp-curl-program'"
                audio-cpp-curl-program))
  (audio-cpp--model-id)
  (when (eq audio-cpp-server-mode 'local)
    (audio-cpp--ensure-server))
  (audio-cpp--hide-recording-overlay)
  (audio-cpp--live-hide-provisional)
  (when (markerp audio-cpp--live-commit-start)
    (set-marker audio-cpp--live-commit-start nil))
  (when (markerp audio-cpp--live-command-boundary)
    (set-marker audio-cpp--live-command-boundary nil))
  (setq audio-cpp--point-buffer (current-buffer)
        audio-cpp--input-file nil
        audio-cpp--live-text ""
        audio-cpp--live-pending ""
        audio-cpp--live-partial nil
        audio-cpp--live-turns nil
        audio-cpp--live-displayed nil
        audio-cpp--live-provisional ""
        audio-cpp--live-raw-committed ""
        audio-cpp--live-inline-inserted nil
        audio-cpp--live-commit-start nil
        audio-cpp--live-command-boundary nil
        audio-cpp--live-command-offset 0
        audio-cpp--command-request nil
        audio-cpp--last-error nil)
  (let ((request-auth-file nil))
    (condition-case err
        (progn
          (run-hooks 'audio-cpp-before-transcription-hook)
	  (when audio-cpp-insert-text-at-point
	    (setq audio-cpp--marker (point-marker)))
          (let* ((ffmpeg-command (audio-cpp--live-capture-command))
		 ;; The live URL resolves the model before auth allocation.
		 (curl-command (audio-cpp--live-command t))
		 (auth-file
                  (progn
                    (setq request-auth-file
                          (cadr (member "--config" curl-command)))
                    request-auth-file))
		 (output (get-buffer-create audio-cpp--stdout-buffer-name))
		 (errors (get-buffer-create audio-cpp--stderr-buffer-name))
		 (ffmpeg-errors
                  (get-buffer-create audio-cpp--ffmpeg-log-buffer-name))
		 (ffmpeg nil))
            (with-current-buffer output (erase-buffer))
            (with-current-buffer errors (erase-buffer))
            (with-current-buffer ffmpeg-errors (erase-buffer))
            (setq audio-cpp--live-process
                  (make-process
                   :name "audio-cpp-live"
                   :command curl-command
                   :connection-type 'pipe
                   :buffer output
                   :stderr errors
                   :coding '(utf-8 . binary)
                   :noquery t
                   :filter #'audio-cpp--live-filter
                   :sentinel
                   (lambda (process event)
                     (audio-cpp--live-sentinel process event auth-file))))
            (process-put audio-cpp--live-process 'audio-cpp-auth-file auth-file)
            (audio-cpp--live-display)
            (audio-cpp--setup-mode-line :show 'recording)
            (setq ffmpeg
                  (make-process
                   :name "audio-cpp-live-input"
                   :command ffmpeg-command
                   :connection-type 'pipe
                   :buffer nil
                   :stderr ffmpeg-errors
                   :coding 'binary
                   :noquery t
                   :filter
                   (lambda (_process chunk)
                     (audio-cpp--send-live-input audio-cpp--live-process chunk))
                   :sentinel #'audio-cpp--live-input-sentinel))
            (setq audio-cpp--live-input-process ffmpeg)
            (process-put ffmpeg 'audio-cpp-capture-backend audio-cpp-recording-backend)
            (audio-cpp--show-recording-overlay)
            (message "audio-cpp: live transcription started; call `audio-cpp-run-live' again to stop")))
      ((error quit)
       (audio-cpp--cleanup-live request-auth-file)
       (signal (car err) (cdr err))))))

(defun audio-cpp-run-live ()
  "Start or stop live PCM transcription.

Audio is captured with FFmpeg, streamed to
`/v1/audio/transcriptions/live', and partial text is shown in
`audio-cpp-live-buffer-name'.  When stopped, the final transcript is
inserted according to `audio-cpp-insert-text-at-point'.

The model must be configured with `\"mode\": \"streaming\"' on the
server.  `audio-cpp-run-live' handles the stop when called again."
  (if (process-live-p audio-cpp--live-process)
      (audio-cpp--stop-live)
    (audio-cpp--start-live)))

;;; Model and language selection

(defun audio-cpp--fetch-model-entries ()
  "Return the model entry alists advertised by the server."
  (let* ((url (audio-cpp--v1-url "models"))
         (auth-args (audio-cpp--auth-headers t))
         (auth-file (cadr auth-args)))
    (with-temp-buffer
      (let ((status
             (unwind-protect
                 (apply #'call-process audio-cpp-curl-program nil t nil
                        (append (list "--silent" "--fail" "--max-time" "10")
                                auth-args
                                (list url)))
               (when auth-file
                 (audio-cpp--cleanup-auth-config auth-file)))))
        (unless (eq status 0)
          (user-error "Could not fetch models from %s" url))
        (let* ((json (audio-cpp--parse-json (buffer-string)))
               (data (alist-get 'data json)))
          (audio-cpp--cache-model-entries (audio-cpp--base-url) data)
          data)))))

(defun audio-cpp--fetch-models ()
  "Return the list of model ids advertised by the server."
  (delq nil (mapcar (lambda (model) (alist-get 'id model))
                    (audio-cpp--fetch-model-entries))))

;;;###autoload
(defun audio-cpp-select-model ()
  "Pick `audio-cpp-model' from the server's /v1/models list."
  (interactive)
  (when (eq audio-cpp-server-mode 'local)
    (audio-cpp--ensure-server))
  (let ((models (audio-cpp--fetch-models)))
    (unless models
      (user-error "The server reported no models"))
    (setq audio-cpp-model
          (completing-read "Model: " models nil nil nil nil
                           (or (and (not (audio-cpp--model-path-p
                                          audio-cpp-model))
                                    audio-cpp-model)
                               (car models))))
    (message "audio-cpp-model is now %s" audio-cpp-model)))

(defun audio-cpp--complete-languages ()
  "Return a completion function for language names."
  (let ((completions (mapcar #'car audio-cpp--languages)))
    (lambda (string pred action)
      (if (eq action 'metadata)
          `(metadata (display-sort-function . ,#'identity))
        (complete-with-action action completions string pred)))))

;;;###autoload
(defun audio-cpp-select-language ()
  "Prompt for a language and set `audio-cpp-language'."
  (interactive)
  (let ((name (completing-read "Language: " (audio-cpp--complete-languages)
                               nil nil nil nil
                               (or (car (rassoc audio-cpp-language
                                                audio-cpp--languages))
                                   "Auto-Detect"))))
    (setq audio-cpp-language
          (or (cdr (assoc name audio-cpp--languages))
              name))
    (message "audio-cpp-language is now %s" audio-cpp-language)))

;;; Input device selection

(defun audio-cpp--parse-avfoundation-devices (output)
  "Return the AVFoundation audio device names listed in ffmpeg OUTPUT.

OUTPUT is the stderr of `ffmpeg -f avfoundation -list_devices true -i
\"\"'.  Only the entries after the \"audio devices:\" header are kept,
in index order."
  (let ((in-audio nil) names)
    (dolist (line (split-string output "\n"))
      (cond
       ((string-match-p "AVFoundation video devices:" line)
        (setq in-audio nil))
       ((string-match-p "AVFoundation audio devices:" line)
        (setq in-audio t))
       ((and in-audio
             (string-match "\\] \\[[0-9]+\\] \\(.+\\)$" line))
        (push (string-trim (match-string 1 line)) names))))
    (nreverse names)))

(defun audio-cpp--parse-dshow-devices (output)
  "Return the DirectShow audio device names listed in ffmpeg OUTPUT."
  (let (names)
    (dolist (line (split-string output "\n"))
      (when (string-match "\"\\([^\"]+\\)\" (audio)" line)
        (push (match-string 1 line) names)))
    (nreverse names)))

(defun audio-cpp--list-input-devices ()
  "Return (LABEL . DEVICE) pairs for the selected microphone backend."
  (pcase audio-cpp-recording-backend
    ('miniaudio (cons '("System default" . nil) (audio-cpp--miniaudio-devices)))
    ('ffmpeg (audio-cpp--list-ffmpeg-input-devices))
    (_ (user-error "Unknown recording backend: %S" audio-cpp-recording-backend))))

(defun audio-cpp--list-ffmpeg-input-devices ()
  "Return a list of (LABEL . DEVICE) for `audio-cpp-input-format'.

DEVICE is the value to store in `audio-cpp-input-device'.  Devices are
addressed by name rather than index, so the choice survives virtual
devices (Zoom, Teams, ...) being added or removed."
  (pcase audio-cpp-input-format
    ((or "avfoundation" "dshow")
     (unless (audio-cpp--server-executable-p audio-cpp-ffmpeg-program)
       (user-error "Can't find `%s'; set `audio-cpp-ffmpeg-program'"
                   audio-cpp-ffmpeg-program))
     (let* ((avf (equal audio-cpp-input-format "avfoundation"))
            (output (with-temp-buffer
                      ;; ffmpeg exits non-zero after listing; that is expected.
                      (call-process audio-cpp-ffmpeg-program nil t nil
                                    "-hide_banner" "-f" audio-cpp-input-format
                                    "-list_devices" "true" "-i"
                                    (if avf "" "dummy"))
                      (buffer-string)))
            (names (if avf
                       (audio-cpp--parse-avfoundation-devices output)
                     (audio-cpp--parse-dshow-devices output))))
       (mapcar (lambda (name)
                 (cons name (if avf (concat ":" name) (concat "audio=" name))))
               names)))
    ("pulse"
     (unless (executable-find "pactl")
       (user-error "Can't find `pactl' to list PulseAudio/PipeWire sources"))
     (cons '("default" . "default")
           (delq nil
                 (mapcar (lambda (line)
                           (let ((fields (split-string line "\t")))
                             (when (cadr fields)
                               (cons (cadr fields) (cadr fields)))))
                         (process-lines "pactl" "list" "short" "sources")))))
    (_ (user-error "Listing devices is not supported for input format `%s'"
                   audio-cpp-input-format))))

;;;###autoload
(defun audio-cpp-select-input-device (&optional device)
  "Prompt for a microphone for the selected recording backend.
Set `audio-cpp-miniaudio-device' or `audio-cpp-input-device'.

Devices are listed with miniaudio, FFmpeg (AVFoundation on macOS, DirectShow on
Windows) or `pactl' (PulseAudio/PipeWire).  The device is stored by
name, for example \":MacBook Pro Microphone\" on macOS.  When called
from Lisp, DEVICE is a device name as shown in the prompt."
  (interactive)
  (let* ((devices (audio-cpp--list-input-devices))
         (label (or device
                    (if devices
                        (completing-read
                         "Input device: " devices nil t nil nil
                         (when (eq audio-cpp-recording-backend 'miniaudio)
                           "System default"))
                      (user-error "No audio input devices found"))))
         (entry (or (assoc label devices)
                    (cl-find label devices :key #'cdr :test #'equal))))
    (unless entry
      (user-error "Unknown audio input device `%s'" label))
    (if (eq audio-cpp-recording-backend 'miniaudio)
        (progn
          (setq audio-cpp-miniaudio-device (cdr entry))
          (message "Miniaudio input device is now %s"
                   (or audio-cpp-miniaudio-device "System default"))
          audio-cpp-miniaudio-device)
      (setq audio-cpp-input-device (cdr entry))
      (message "audio-cpp-input-device is now %s" audio-cpp-input-device)
      audio-cpp-input-device)))

;;; Text to speech

(defun audio-cpp--json-options (options)
  "Normalize OPTIONS to an alist suitable for `json-encode'."
  (cond
   ((null options) nil)
   ((keywordp (car options))
    (cl-loop for (key value) on options by #'cddr
             collect (cons (substring (symbol-name key) 1) value)))
   (t options)))

(defun audio-cpp--speech-json (text)
  "Return the JSON request body for speaking TEXT."
  (json-encode
   (append
    (list (cons "model" (audio-cpp--model-id
                         (or audio-cpp-tts-model audio-cpp-model)))
          (cons "input" text))
    (when (and (stringp audio-cpp-tts-voice)
               (not (string-empty-p audio-cpp-tts-voice)))
      (list (cons "voice" audio-cpp-tts-voice)))
    (when audio-cpp-tts-options
      (list (cons "options" (audio-cpp--json-options audio-cpp-tts-options))))
    (when (and (stringp audio-cpp-tts-response-format)
               (not (string-empty-p audio-cpp-tts-response-format)))
      (list (cons "response_format" audio-cpp-tts-response-format))))))

(defun audio-cpp--speech-command (json-file output-file &optional request)
  "Return the curl command that writes speech to OUTPUT-FILE.

JSON-FILE contains the request body.  REQUEST marks auth files as
request-owned."
  (let* ((url (audio-cpp--api-url "speech"))
         (auth-args (audio-cpp--auth-headers request)))
    (append
     (list audio-cpp-curl-program
           "--silent" "--show-error" "--fail-with-body"
           "-X" "POST"
           "-H" "Content-Type: application/json")
     auth-args
     (list "--data-binary" (concat "@" json-file)
           "-o" output-file
           url))))

(defun audio-cpp--file-error-message (file)
  "Return a readable error from FILE, or the last process output."
  (let ((body (when (and (file-exists-p file)
                         (> (file-attribute-size (file-attributes file)) 0))
                (with-temp-buffer
                  (insert-file-contents file nil 0 8192)
                  (buffer-string))))
        (stderr (audio-cpp--buffer-string-safe audio-cpp--stderr-buffer-name)))
    (or (audio-cpp--error-message body)
        (and (stringp stderr)
             (not (string-empty-p (string-trim stderr)))
             (string-trim stderr))
        "the speech request failed")))

(defun audio-cpp--speak (text)
  "Generate speech for TEXT and play it."
  (unless (and (stringp text) (not (string-empty-p (string-trim text))))
    (user-error "Nothing to speak"))
  (unless (audio-cpp--server-executable-p audio-cpp-curl-program)
    (user-error "Can't find `%s'; set `audio-cpp-curl-program'"
                audio-cpp-curl-program))
  (unless (audio-cpp--server-executable-p audio-cpp-tts-player)
    (user-error "Can't find audio player `%s'; set `audio-cpp-tts-player'"
                audio-cpp-tts-player))
  (when (and (eq audio-cpp-server-mode 'openai)
             (not (and (stringp audio-cpp-api-key)
                       (not (string-empty-p audio-cpp-api-key)))))
    (user-error "Set `audio-cpp-api-key' for `openai' server mode"))
  (let ((json (audio-cpp--speech-json (string-trim text))))
    (when (eq audio-cpp-server-mode 'local)
      (audio-cpp--ensure-server))
    (let ((json-file (with-file-modes #o600
                       (make-temp-file "audio-cpp-tts-" nil ".json")))
          (output-file (with-file-modes #o600
                         (make-temp-file "audio-cpp-tts-" nil ".wav")))
          (errors (get-buffer-create audio-cpp--stderr-buffer-name))
          (auth-file nil))
      (message "audio-cpp: generating speech")
      (with-current-buffer errors (erase-buffer))
      (with-temp-file json-file
        (insert json))
      (condition-case err
          (let* ((command (audio-cpp--speech-command
                           json-file output-file t)))
            (setq auth-file (cadr (member "--config" command)))
            (make-process
             :name "audio-cpp-tts"
             :command command
             :connection-type 'pipe
             :buffer nil
             :stderr errors
             :coding 'binary
             :noquery t
             :sentinel
             (lambda (_process event)
               (unwind-protect
                   (cond
                    ((string= event "finished\n")
                     (if (and (file-exists-p output-file)
                              (> (file-attribute-size
                                  (file-attributes output-file))
                                 0))
                         (audio-cpp--play-file output-file)
                       (audio-cpp--report-failure
                        "The speech request produced no audio")))
                    ((string-match-p "exited abnormally with code" event)
                     (audio-cpp--report-failure
                      "%s" (audio-cpp--file-error-message output-file)))
                    ((string-match-p "\\(?:killed\\|terminated\\)" event)
                     (message "audio-cpp: speech request cancelled")))
                 (audio-cpp--delete-temp-file json-file)
                 (when auth-file
                   (audio-cpp--cleanup-auth-config auth-file))
                 (unless (string= event "finished\n")
                   (audio-cpp--delete-temp-file output-file))))))
        (error
         (audio-cpp--delete-temp-file json-file)
         (audio-cpp--delete-temp-file output-file)
         (when auth-file
           (audio-cpp--cleanup-auth-config auth-file))
         (signal (car err) (cdr err)))))))

(defun audio-cpp--play-file (file)
  "Play audio FILE with `audio-cpp-tts-player'."
  (unless (audio-cpp--server-executable-p audio-cpp-tts-player)
    (user-error "Can't find audio player `%s'; set `audio-cpp-tts-player'"
                audio-cpp-tts-player))
  (message "audio-cpp: playing %s" file)
  (condition-case err
      (let ((process
             (apply #'start-process
                    "audio-cpp-player" nil
                    audio-cpp-tts-player
                    (append audio-cpp-tts-player-args (list file)))))
        (set-process-sentinel
         process
         (lambda (process event)
           (when (audio-cpp--terminal-event-p process event)
             (unless audio-cpp-tts-keep-audio
               (audio-cpp--delete-temp-file file))))))
    (error
     (unless audio-cpp-tts-keep-audio
       (audio-cpp--delete-temp-file file))
     (signal (car err) (cdr err)))))

;;;###autoload
(defun audio-cpp-speak (text)
  "Generate and play speech for TEXT.

Interactively, use the active region when there is one, otherwise
prompt for text.  Uses `audio-cpp-tts-model' (or `audio-cpp-model'),
`audio-cpp-tts-voice' and `audio-cpp-tts-options'."
  (interactive
   (list (if (use-region-p)
             (buffer-substring-no-properties (region-beginning) (region-end))
           (read-string "Text to speak: "))))
  (audio-cpp--speak text))

(defun audio-cpp-speak-region (start end)
  "Generate and play speech for the region between START and END."
  (audio-cpp--speak (buffer-substring-no-properties start end)))

(require 'audio-cpp-hold)

(provide 'audio-cpp)
;;; audio-cpp.el ends here
