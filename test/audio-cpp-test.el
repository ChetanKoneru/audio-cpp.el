;;; audio-cpp-test.el --- Tests for audio-cpp.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;;
;; Run the tests in Emacs with `ert-run-tests-batch' after loading this file.

;;; Code:

(require 'ert)
(require 'org)
(require 'audio-cpp)

(defmacro audio-cpp-test--with-settings (&rest body)
  "Run BODY with deterministic request settings."
  (declare (indent 0))
  `(let ((audio-cpp-model "qwen3-asr")
         (audio-cpp-language "en")
         (audio-cpp-prompt nil)
         (audio-cpp-api-key nil)
         (audio-cpp-baseurl "http://127.0.0.1:8080")
         (audio-cpp-server-mode 'remote)
         (audio-cpp-curl-program "curl")
         (audio-cpp-ffmpeg-program "ffmpeg")
         (audio-cpp-sample-rate 16000)
         (audio-cpp-channels 1)
         (audio-cpp-tts-model nil)
         (audio-cpp-tts-voice nil)
         (audio-cpp-tts-options nil)
         (audio-cpp-tts-response-format nil)
         (audio-cpp-live-query-params nil))
     ,@body))

(ert-deftest audio-cpp-test-api-url ()
  (audio-cpp-test--with-settings
    (should (equal (audio-cpp--api-url "transcriptions")
                   "http://127.0.0.1:8080/v1/audio/transcriptions"))
    (let ((audio-cpp-baseurl "http://127.0.0.1:8080/"))
      (should (equal (audio-cpp--api-url "speech")
                     "http://127.0.0.1:8080/v1/audio/speech")))
    (let ((audio-cpp-baseurl "https://api.openai.com/v1"))
      (should (equal (audio-cpp--api-url "transcriptions")
                     "https://api.openai.com/v1/audio/transcriptions")))
    (let ((audio-cpp-baseurl "https://example.test/v1/audio"))
      (should (equal (audio-cpp--api-url "transcriptions")
                     "https://example.test/v1/audio/transcriptions")))))

(ert-deftest audio-cpp-test-v1-url ()
  (audio-cpp-test--with-settings
    (should (equal (audio-cpp--v1-url "models")
                   "http://127.0.0.1:8080/v1/models"))
    (let ((audio-cpp-baseurl "http://localhost:9000/v1"))
      (should (equal (audio-cpp--v1-url "models")
                     "http://localhost:9000/v1/models")))
    (let ((audio-cpp-baseurl "http://localhost:9000/v1/audio"))
      (should (equal (audio-cpp--v1-url "models")
                     "http://localhost:9000/v1/models")))))

(ert-deftest audio-cpp-test-health-url ()
  (audio-cpp-test--with-settings
    (should (equal (audio-cpp--health-url)
                   "http://127.0.0.1:8080/health"))
    (let ((audio-cpp-baseurl "https://api.openai.com/v1"))
      (should (equal (audio-cpp--health-url)
                     "https://api.openai.com/health")))))

(ert-deftest audio-cpp-test-transcription-command-plain ()
  (audio-cpp-test--with-settings
    (let ((command (audio-cpp--transcription-command "/tmp/a.wav")))
      (should (member "--form-string" command))
      (should (member "model=qwen3-asr" command))
      (should (member "language=en" command))
      (should (member "-F" command))
      (should (member "file=@/tmp/a.wav" command))
      (should (member "http://127.0.0.1:8080/v1/audio/transcriptions" command))
      (should-not (member "stream=true" command))
      (should-not (member "--no-buffer" command))
      (should-not (member "prompt=" command)))))

(ert-deftest audio-cpp-test-transcription-command-details-and-stream ()
  (audio-cpp-test--with-settings
    (let ((command (audio-cpp--transcription-command
                    "/tmp/a.wav" t nil)))
      (should (member "http://127.0.0.1:8080/v1/audio/transcriptions/details"
                      command)))
    (let ((command (audio-cpp--transcription-command
                    "/tmp/a.wav" nil t)))
      (should (member "--no-buffer" command))
      (should (member "stream=true" command)))))

(ert-deftest audio-cpp-test-transcription-language-auto-omitted ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-language "auto"))
      (let ((command (audio-cpp--transcription-command "/tmp/a.wav")))
        (should-not (cl-find-if (lambda (item)
                                  (string-prefix-p "language=" item))
                                command))))
    (let ((audio-cpp-language nil))
      (let ((command (audio-cpp--transcription-command "/tmp/a.wav")))
        (should-not (cl-find-if (lambda (item)
                                  (string-prefix-p "language=" item))
                                command))))))

(ert-deftest audio-cpp-test-transcription-prompt-and-auth ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-prompt "audio.cpp @ home")
          (audio-cpp-api-key "secret"))
      (unwind-protect
          (let ((command (audio-cpp--transcription-command "/tmp/a.wav")))
            (should (member "prompt=audio.cpp @ home" command))
            (should (member "--config" command))
            (should (stringp audio-cpp--auth-config-file))
            (should (file-exists-p audio-cpp--auth-config-file))
            (should-not (cl-find-if (lambda (arg)
                                      (string-match-p "secret" arg))
                                    command))
            (with-temp-buffer
              (insert-file-contents audio-cpp--auth-config-file)
              (should (string-match-p
                       "Authorization: Bearer secret" (buffer-string)))))
        (audio-cpp--cleanup-auth-config)))))

(ert-deftest audio-cpp-test-required-model ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-model nil))
      (should-error (audio-cpp--required-model) :type 'user-error))))

(ert-deftest audio-cpp-test-parse-plain-response ()
  (let ((result (audio-cpp--parse-transcription-response
                 "{\"text\":\" hello world \",\"timing\":{\"wall_ms\":12.5}}")))
    (should (equal (audio-cpp--result-text result) "hello world"))
    (should (equal (alist-get 'wall_ms (alist-get 'timing result)) 12.5)))
  (should-error (audio-cpp--parse-transcription-response "not json")))

(ert-deftest audio-cpp-test-parse-sse-deltas-and-done ()
  (let* ((raw (concat
               "data: {\"type\":\"transcript.text.delta\",\"delta\":\"hello\"}\n\n"
               "data: {\"type\":\"transcript.text.delta\",\"delta\":\" world\"}\n\n"
               "data: {\"type\":\"transcript.text.done\",\"text\":\"hello world\","
               "\"language\":\"en\",\"timing\":{\"wall_ms\":8.0}}\n\n"
               "data: [DONE]\n\n"))
         (result (audio-cpp--parse-sse-result raw)))
    (should (equal (audio-cpp--result-text result) "hello world"))
    (should (equal (alist-get 'language result) "en"))
    (should (equal (alist-get 'wall_ms (alist-get 'timing result)) 8.0))))

(ert-deftest audio-cpp-test-parse-sse-partial-is-provisional ()
  (let* ((raw (concat
               "data: {\"type\":\"transcript.text.partial\",\"text\":\"helo\"}\n\n"
               "data: {\"type\":\"transcript.text.partial\",\"text\":\"hello\"}\n\n"
               "data: {\"type\":\"transcript.text.done\",\"text\":\"hello\"}\n\n"))
         (result (audio-cpp--parse-sse-result raw)))
    (should (equal (audio-cpp--result-text result) "hello"))))

(ert-deftest audio-cpp-test-parse-sse-diarization ()
  (let* ((raw (concat
               "data: {\"type\":\"diarization.delta\",\"speaker_turns\":"
               "[{\"start_sample\":0,\"end_sample\":16000,\"speaker_id\":\"speaker_0\"}]}\n\n"
               "data: {\"type\":\"diarization.done\",\"speaker_turns\":"
               "[{\"start_sample\":0,\"end_sample\":16000,\"speaker_id\":\"speaker_0\"}],"
               "\"sample_rate\":16000}\n\n"
               "data: [DONE]\n\n"))
         (result (audio-cpp--parse-sse-result raw)))
    (should (equal (audio-cpp--result-text result) ""))
    (should (= (length (alist-get 'speaker_turns result)) 1))
    (should (equal (alist-get 'sample_rate result) 16000))))

(ert-deftest audio-cpp-test-parse-sse-error-event ()
  (should-error
   (audio-cpp--parse-sse-result
    "data: {\"type\":\"error\",\"error\":{\"message\":\"model is busy\"}}\n\n")
   :type 'error))

(ert-deftest audio-cpp-test-format-result ()
  (let* ((result
          '((text . "hello world")
            (language . "en")
            (sample_rate . 16000)
            (timing . ((wall_ms . 412.7)
                       (audio_duration_ms . 2400.0)
                       (rtf . 0.17)))
            (words . (((word . "hello")
                       (start_sample . 0)
                       (end_sample . 16000)
                       (confidence . 0.98))))
            (speaker_turns . (((speaker_id . "speaker_0")
                               (start_sample . 0)
                               (end_sample . 32000)
                               (confidence . 0.9))))))
         (formatted (audio-cpp--format-result result)))
    (should (string-match-p "hello world" formatted))
    (should (string-match-p "Language: en" formatted))
    (should (string-match-p "RTF 0.17" formatted))
    (should (string-match-p "0.00-1.00s  hello (0.98)" formatted))
    (should (string-match-p "speaker_0  0.00-2.00s (0.90)" formatted))))

(ert-deftest audio-cpp-test-record-command-from-device ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp--input-file nil)
          (audio-cpp-input-format "pulse")
          (audio-cpp-input-device "default")
          (audio-cpp-recording-timeout 5)
          (exec-path nil))
      ;; This test constructs arguments without invoking an installed FFmpeg.
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (_program &optional _remote) "/mock/bin/ffmpeg")))
        (let ((command (audio-cpp--record-command "/tmp/x.wav")))
          (should (equal (car command) "ffmpeg"))
          (should (member "-f" command))
          (should (member "pulse" command))
          (should (member "-t" command))
          (should (member "5" command))
          (should (equal (car (last command)) "/tmp/x.wav")))))))

(ert-deftest audio-cpp-test-record-command-from-file ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp--input-file "/tmp/input.mp3")
          (audio-cpp-input-format "pulse")
          (audio-cpp-input-device "default")
          (audio-cpp-recording-timeout 5)
          (exec-path nil))
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (_program &optional _remote) "/mock/bin/ffmpeg")))
        (let ((command (audio-cpp--record-command "/tmp/x.wav")))
          (should-not (member "-f" command))
          (should-not (member "-t" command))
          (should (member "/tmp/input.mp3" command)))))))

(ert-deftest audio-cpp-test-record-command-requires-ffmpeg ()
  (audio-cpp-test--with-settings
    (let ((exec-path nil))
      (should-error (audio-cpp--record-command "/tmp/x.wav")
                    :type 'user-error))))

(ert-deftest audio-cpp-test-live-url ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-language "en-US")
          (audio-cpp-prompt "hot words & spelling"))
      (let ((url (audio-cpp--live-url)))
        (should (string-prefix-p
                 "http://127.0.0.1:8080/v1/audio/transcriptions/live?"
                 url))
        (should (string-match-p "model=qwen3-asr" url))
        (should (string-match-p "sample_rate=16000" url))
        (should (string-match-p "channels=1" url))
        (should (string-match-p "sample_format=s16le" url))
        (should (string-match-p "language=en-US" url))
        (should (string-match-p
                 "prompt=hot%20words%20%26%20spelling" url))))
    (let ((audio-cpp-live-query-params
           '(("idle_timeout_ms" . "60000")
             ("sample_rate" . "48000"))))
      (let ((url (audio-cpp--live-url)))
        (should (string-match-p "idle_timeout_ms=60000" url))
        (should (string-match-p "sample_rate=48000" url))
        (should-not (string-match-p "sample_rate=16000" url))))))

(ert-deftest audio-cpp-test-speech-json ()
  (audio-cpp-test--with-settings
    (let* ((audio-cpp-tts-model "kokoro")
           (audio-cpp-tts-voice "af_heart")
           (audio-cpp-tts-options '((instruct . "A calm narrator.")))
           (json (audio-cpp--speech-json "Hello."))
           (parsed (audio-cpp--parse-json json)))
      (should (equal (alist-get 'model parsed) "kokoro"))
      (should (equal (alist-get 'input parsed) "Hello."))
      (should (equal (alist-get 'voice parsed) "af_heart"))
      (should (equal (alist-get 'instruct (alist-get 'options parsed))
                     "A calm narrator.")))
    (let* ((audio-cpp-tts-options '(:seed 42))
           (parsed (audio-cpp--parse-json
                    (audio-cpp--speech-json "Hi"))))
      (should (equal (alist-get 'seed (alist-get 'options parsed)) 42)))))

(ert-deftest audio-cpp-test-insert-result-at-point ()
  (with-temp-buffer
    (insert "before ")
    (setq audio-cpp--point-buffer (current-buffer))
    (setq audio-cpp--marker (point-marker))
    (goto-char (point-min))
    (let ((audio-cpp-insert-text-at-point t)
          (audio-cpp-return-cursor 'start)
          (audio-cpp-after-insert-hook nil))
      (audio-cpp--insert-result "after"))
    (should (equal (buffer-string) "before after"))
    (should (= (point) 8))))

(ert-deftest audio-cpp-test-insert-result-to-buffer ()
  (let ((audio-cpp-insert-text-at-point nil)
        (audio-cpp-display-transcription-buffer nil)
        (audio-cpp-transcription-buffer-name-function
         #'audio-cpp--simple-transcription-buffer-name)
        (audio-cpp-after-insert-hook nil))
    (unwind-protect
        (progn
          (audio-cpp--insert-result "transcript")
          (should (equal (with-current-buffer "*audio-cpp-transcription*"
                           (buffer-string))
                         "transcript")))
      (when (get-buffer "*audio-cpp-transcription*")
        (kill-buffer "*audio-cpp-transcription*")))))

(ert-deftest audio-cpp-test-error-message ()
  (should (equal (audio-cpp--error-message
                  "{\"error\":{\"message\":\"model is busy\"}}")
                 "model is busy"))
  (should (equal (audio-cpp--error-message
                  "{\"error\":\"bad request\"}")
                 "bad request"))
  (should-not (audio-cpp--error-message "not json")))

(ert-deftest audio-cpp-test-live-command ()
  (audio-cpp-test--with-settings
    (let ((command (audio-cpp--live-command)))
      (should (member "-T" command))
      (should (member "-" command))
      (should (member "Expect:" command))
      (should (member "POST" command))
      (should (cl-find-if (lambda (item)
                            (string-prefix-p
                             "http://127.0.0.1:8080/v1/audio/transcriptions/live?"
                             item))
                          command)))))

(ert-deftest audio-cpp-test-speech-command ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-api-key "secret"))
      (unwind-protect
          (let ((command (audio-cpp--speech-command "/tmp/req.json" "/tmp/out.wav")))
            (should (member "--config" command))
            (should-not (cl-find-if (lambda (arg)
                                      (string-match-p "secret" arg))
                                    command))
            (should (member "Content-Type: application/json" command))
            (should (member "@/tmp/req.json" command))
            (should (member "/tmp/out.wav" command))
            (should (member "http://127.0.0.1:8080/v1/audio/speech" command)))
        (audio-cpp--cleanup-auth-config)))))

(ert-deftest audio-cpp-test-server-command ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-server-command "/bin/sh")
          (audio-cpp-server-config "/tmp/server.json")
          (audio-cpp-server-args '("--no-ui"))
          (audio-cpp-baseurl "http://127.0.0.1:9999"))
      (let ((command (audio-cpp--server-command)))
        (should (equal (car command) "/bin/sh"))
        (should (member "--config" command))
        (should (member "/tmp/server.json" command))
        (should (member "--host" command))
        (should (member "127.0.0.1" command))
        (should (member "--port" command))
        (should (member "9999" command))
        (should (member "--no-ui" command))))))

(ert-deftest audio-cpp-test-validation ()
  (audio-cpp-test--with-settings
    (let ((audio-cpp-server-mode 'openai))
      (should-error (audio-cpp--validate-transcription-settings nil)
                    :type 'user-error))
    (let ((audio-cpp-stream t))
      (should-error (audio-cpp--validate-transcription-settings t)
                    :type 'user-error))))

(ert-deftest audio-cpp-test-json-options ()
  (should (equal (audio-cpp--json-options '(:seed 42 :instruct "calm"))
                 '(("seed" . 42) ("instruct" . "calm"))))
  (should (equal (audio-cpp--json-options '(("seed" . 1)))
                 '(("seed" . 1))))
  (should-not (audio-cpp--json-options nil)))

(ert-deftest audio-cpp-test-format-timing ()
  (should (equal (audio-cpp--format-timing
                  '((wall_ms . 12.5)
                    (audio_duration_ms . 1000.0)
                    (rtf . 0.01)))
                 "wall 12.5 ms, audio 1000.0 ms, RTF 0.01"))
  (should (equal (audio-cpp--format-timing '((ttft_ms . 120.008)))
                 "TTFT 120.0 ms"))
  (should-not (audio-cpp--format-timing '((unknown . 1))))
  (should-not (audio-cpp--format-timing nil))
  (let ((formatted (audio-cpp--format-result
                    '((text . "hello")
                      (timing . ((ttft_ms . 120.0)))))))
    (should (string-match-p "TTFT 120.0 ms" formatted))
    (should-not (string-match-p "Timing:\n" formatted))))

(ert-deftest audio-cpp-test-format-span-invalid-rate ()
  (should (equal (audio-cpp--format-span '((start_sample . 160)) 0) "?"))
  (should (equal (audio-cpp--format-span '((start_sample . 160)) -1) "?"))
  (should (equal (audio-cpp--format-span
                  '((start_sample . 0) (end_sample . 160))
                  16000)
                 "0.00-0.01s")))

(ert-deftest audio-cpp-test-after-transcription-hook-resets-point ()
  (let ((audio-cpp-insert-text-at-point nil)
        (audio-cpp-display-transcription-buffer nil)
        (audio-cpp-transcription-buffer-name-function
         (lambda () "*audio-cpp-test-hook*"))
        (audio-cpp-after-transcription-hook
         (list (lambda ()
                 (insert "A")
                 (goto-char (point-max)))
               (lambda ()
                 (insert "B")))))
    (unwind-protect
        (progn
          (audio-cpp--deliver-text "x")
          (should (equal (with-current-buffer "*audio-cpp-test-hook*"
                           (buffer-string))
                         "BAx")))
      (when (get-buffer "*audio-cpp-test-hook*")
        (kill-buffer "*audio-cpp-test-hook*")))))

(ert-deftest audio-cpp-test-after-transcription-hook-can-discard ()
  (let ((audio-cpp-insert-text-at-point nil)
        (audio-cpp-display-transcription-buffer nil)
        (audio-cpp-transcription-buffer-name-function
         (lambda () "*audio-cpp-test-discard*"))
        (audio-cpp-after-transcription-hook
         (list (lambda () (erase-buffer)))))
    (unwind-protect
        (progn
          (audio-cpp--deliver-text "x")
          (should-not (get-buffer "*audio-cpp-test-discard*")))
      (when (get-buffer "*audio-cpp-test-discard*")
        (kill-buffer "*audio-cpp-test-discard*")))))

(ert-deftest audio-cpp-test-details-not-auto-displayed ()
  (let ((audio-cpp-insert-text-at-point nil)
        (audio-cpp-display-transcription-buffer nil)
        (audio-cpp-transcription-buffer-name-function
         (lambda () "*audio-cpp-test-details*"))
        (audio-cpp-result-buffer-name "*audio-cpp-test-result*")
        (audio-cpp-after-transcription-hook nil)
        (audio-cpp--details-request t))
    (unwind-protect
        (progn
          (audio-cpp--deliver-result
           '((text . "hello")
             (words . (((word . "hello"))))))
          (should-not (get-buffer "*audio-cpp-test-result*")))
      (when (get-buffer "*audio-cpp-test-details*")
        (kill-buffer "*audio-cpp-test-details*"))
      (when (get-buffer "*audio-cpp-test-result*")
        (kill-buffer "*audio-cpp-test-result*")))))

(ert-deftest audio-cpp-test-recording-overlay ()
  (with-temp-buffer
    (insert "abc")
    (setq audio-cpp--marker (point-marker))
    (let ((audio-cpp-recording-indicator "MIC")
          (audio-cpp-insert-text-at-point t))
      (unwind-protect
          (progn
            (audio-cpp--show-recording-overlay)
            (should (overlayp audio-cpp--recording-overlay))
            (should (equal (overlay-get audio-cpp--recording-overlay
                                        'before-string)
                           (propertize "MIC" 'face 'warning)))
            (audio-cpp--hide-recording-overlay)
            (should-not audio-cpp--recording-overlay))
        (audio-cpp--hide-recording-overlay)
        (set-marker audio-cpp--marker nil)))))

(ert-deftest audio-cpp-test-cleanup-live-preserves-error-buffers ()
  (let ((audio-cpp--last-error "Boom")
        (audio-cpp-live-buffer-name "*audio-cpp-test-live*")
        (audio-cpp--live-process nil)
        (audio-cpp--live-input-process nil))
    (get-buffer-create audio-cpp-live-buffer-name)
    (get-buffer-create audio-cpp--stdout-buffer-name)
    (get-buffer-create audio-cpp--stderr-buffer-name)
    (unwind-protect
        (progn
          (audio-cpp--cleanup-live)
          (should (buffer-live-p (get-buffer audio-cpp-live-buffer-name)))
          (should (buffer-live-p (get-buffer audio-cpp--stdout-buffer-name)))
          (should (buffer-live-p (get-buffer audio-cpp--stderr-buffer-name))))
      (dolist (name (list audio-cpp-live-buffer-name
                          audio-cpp--stdout-buffer-name
                          audio-cpp--stderr-buffer-name))
        (when (get-buffer name)
          (kill-buffer name))))))

(ert-deftest audio-cpp-test-handle-active-session ()
  (let ((audio-cpp--transcribing-process nil)
        (audio-cpp--recording-process 'recording)
        (audio-cpp--live-process nil)
        interrupted)
    (cl-letf (((symbol-function 'process-live-p)
               (lambda (process) (eq process 'recording)))
              ((symbol-function 'interrupt-process)
               (lambda (process) (setq interrupted process))))
      (should (audio-cpp--handle-active-session))
      (should (eq interrupted 'recording))))
  (let ((audio-cpp--transcribing-process 'transcribing)
        (audio-cpp--recording-process nil)
        (audio-cpp--live-process nil)
        killed)
    (cl-letf (((symbol-function 'process-live-p)
               (lambda (process) (eq process 'transcribing)))
              ((symbol-function 'yes-or-no-p)
               (lambda (&rest _) t))
              ((symbol-function 'kill-process)
               (lambda (process) (setq killed process))))
      (should (audio-cpp--handle-active-session))
      (should (eq killed 'transcribing)))))

(ert-deftest audio-cpp-test-model-path-resolution ()
  (should (audio-cpp--model-path-p
           "/home/user/models/Parakeet-Dir/parakeet-f16.gguf"))
  (should (audio-cpp--model-path-p "~/models/model.gguf"))
  (should-not (audio-cpp--model-path-p "parakeet-tdt-0.6b-v3"))
  (let ((entries '(((id . "parakeet")
                    (path . "/home/user/models/Parakeet-Dir")))))
    (cl-letf (((symbol-function 'audio-cpp--fetch-model-entries)
               (lambda () entries)))
      (should (equal
               (audio-cpp--model-id
                "/home/user/models/Parakeet-Dir/parakeet-f16.gguf")
               "parakeet"))
      (should (equal (audio-cpp--model-id "parakeet")
                     "parakeet"))
      (should-error
       (audio-cpp--model-id "/home/user/models/Other/model.gguf")
       :type 'user-error))))

(defvar audio-cpp-test-custom-result nil)

(ert-deftest audio-cpp-test-parse-number ()
  (should (= (audio-cpp-parse-number "42") 42))
  (should (= (audio-cpp-parse-number "forty two") 42))
  (should (= (audio-cpp-parse-number "one hundred and five") 105))
  (should (= (audio-cpp--count nil) 1))
  (should-not (audio-cpp-parse-number "five hundred hundred" t t)))

(ert-deftest audio-cpp-test-corrections ()
  (let ((audio-cpp-corrections-learned '(("maggot" . "Magit")))
        (audio-cpp-corrections nil))
    (should (equal (audio-cpp-apply-corrections "open maggot now")
                   "open Magit now")))
  (let ((audio-cpp-corrections-learned nil)
        (audio-cpp-corrections '(("in it yell" . "init.el"))))
    (should (equal (audio-cpp-apply-corrections "open in it yell")
                   "open init.el"))))

(ert-deftest audio-cpp-test-command-chain ()
  (with-temp-buffer
    (org-mode)
    (insert "hello world")
    (goto-char (point-max))
    (should (audio-cpp-run-command-text
             "select last word and then format bold"))
    (should (equal (buffer-string) "hello *world*"))))

(ert-deftest audio-cpp-test-target-and-replace ()
  (with-temp-buffer
    (org-mode)
    (insert "alpha beta gamma beta")
    (goto-char (point-min))
    (should (audio-cpp-run-command-text
             "replace beta with delta in whole buffer"))
    (should (equal (buffer-string) "alpha delta gamma delta")))
  (with-temp-buffer
    (org-mode)
    (insert "one two three four")
    (goto-char (point-max))
    (should (audio-cpp-run-command-text "delete last two words"))
    (should (equal (buffer-string) "one two "))))

(ert-deftest audio-cpp-test-structure-dictation ()
  (with-temp-buffer
    (org-mode)
    (audio-cpp-insert-dictation "First. New heading. Next steps. Body.")
    (should (string-match-p "\\* Next steps" (buffer-string)))
    (should (string-match-p "Body\\." (buffer-string))))
  (with-temp-buffer
    (org-mode)
    (audio-cpp-insert-dictation "New item, buy milk. New item, call mum.")
    (should (string-match-p "^- Buy milk" (buffer-string)))
    (should (string-match-p "^- Call mum" (buffer-string)))))

(ert-deftest audio-cpp-test-wake-command ()
  (with-temp-buffer
    (org-mode)
    (insert "hello world")
    (goto-char (point-max))
    (let ((audio-cpp--last-dictation nil))
      (audio-cpp-insert-dictation "okay select last word"))
    (should (equal (buffer-string) "hello world"))
    (should (equal (buffer-substring-no-properties
                    (region-beginning) (region-end))
                   "world"))))

(ert-deftest audio-cpp-test-custom-command ()
  (let ((audio-cpp-extra-commands
         '(("say \\(.+\\)"
            (lambda (word) (setq audio-cpp-test-custom-result word))
            "say WORD")))
        (audio-cpp-test-custom-result nil))
    (should (audio-cpp-run-command-text "say hello"))
    (should (equal audio-cpp-test-custom-result "hello"))))

(ert-deftest audio-cpp-test-live-provisional ()
  (with-temp-buffer
    (insert "pre:")
    (setq audio-cpp--marker (point-marker)
          audio-cpp--live-provisional ""
          audio-cpp--live-raw-committed ""
          audio-cpp--live-inline-inserted nil
          audio-cpp--live-commit-start nil)
    (let ((audio-cpp-insert-text-at-point t)
          (audio-cpp-live-inline t))
      (unwind-protect
          (progn
            (audio-cpp--live-note-delta "hello ")
            (should (equal audio-cpp--live-provisional "hello "))
            (should (overlayp audio-cpp--live-overlay))
            (audio-cpp--live-commit-provisional)
            (should (equal (buffer-string) "pre:hello "))
            (audio-cpp--live-note-done "hello world")
            (should (equal (buffer-string) "pre:hello world")))
        (audio-cpp--live-hide-provisional)
        (when (markerp audio-cpp--live-commit-start)
          (set-marker audio-cpp--live-commit-start nil))
        (set-marker audio-cpp--marker nil))))
  (with-temp-buffer
    (insert "pre:")
    (setq audio-cpp--marker (point-marker)
          audio-cpp--live-provisional ""
          audio-cpp--live-raw-committed ""
          audio-cpp--live-inline-inserted nil
          audio-cpp--live-commit-start nil)
    (let ((audio-cpp-insert-text-at-point t)
          (audio-cpp-live-inline t))
      (unwind-protect
          (progn
            (audio-cpp--live-note-delta "hello ")
            (audio-cpp--live-commit-provisional)
            (should (equal (buffer-string) "pre:hello "))
            (audio-cpp--live-note-done "Hello.")
            (should (equal (buffer-string) "pre:Hello.")))
        (audio-cpp--live-hide-provisional)
        (when (markerp audio-cpp--live-commit-start)
          (set-marker audio-cpp--live-commit-start nil))
        (set-marker audio-cpp--marker nil)))))

(ert-deftest audio-cpp-test-security-helpers ()
  (let ((audio-cpp-baseurl "file:///etc/passwd"))
    (should-error (audio-cpp--base-url) :type 'user-error))
  (should (equal (audio-cpp--quote-curl-file "/tmp/a.wav") "@/tmp/a.wav"))
  (should (equal (audio-cpp--quote-curl-file "/tmp/a,b;c.wav")
                 "@\"/tmp/a,b;c.wav\""))
  (should (equal (audio-cpp--sanitize-terminal-text "hi\e[31m\nthere\a")
                 "hi[31m there"))
  (let ((audio-cpp-terminal-newline-policy 'keep))
    (should (equal (audio-cpp--sanitize-terminal-text "hi\e[31m\nthere\a")
                   "hi[31m\nthere"))))

(ert-deftest audio-cpp-test-run-command-confirmation ()
  (let ((ran nil))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_prompt) nil))
              ((symbol-function 'call-interactively)
               (lambda (cmd) (setq ran cmd))))
      (let ((audio-cpp-confirm-run-command t)
            (audio-cpp-safe-commands nil))
        (audio-cpp-cmd-run-command "forward char")
        (should-not ran))
      (let ((audio-cpp-confirm-run-command t)
            (audio-cpp-safe-commands '(forward-char)))
        (audio-cpp-cmd-run-command "forward char")
        (should (eq ran 'forward-char))))))

(ert-deftest audio-cpp-test-hold-basics ()
  (should (audio-cpp--typing-command-p 'self-insert-command))
  (should-not (audio-cpp--typing-command-p 'ignore))
  (unwind-protect
      (progn
        (audio-cpp-mode 1)
        (should (eq (lookup-key audio-cpp-mode-map (kbd "<f7>"))
                    'audio-cpp--voice-key-dispatch)))
    (audio-cpp-mode -1)))

(ert-deftest audio-cpp-test-format-toggle ()
  (with-temp-buffer
    (org-mode)
    (insert "hello world")
    (goto-char (point-max))
    (should (audio-cpp-run-command-text "format bold last word"))
    (should (equal (buffer-string) "hello *world*"))
    (should (audio-cpp-run-command-text "format bold last word"))
    (should (equal (buffer-string) "hello world"))))

(ert-deftest audio-cpp-test-command-wake-prefix ()
  (with-temp-buffer
    (org-mode)
    (insert "hello world")
    (goto-char (point-max))
    (should (audio-cpp-run-command-text "okay select last word"))
    (should (equal (buffer-substring-no-properties
                    (region-beginning) (region-end))
                   "world"))))

(ert-deftest audio-cpp-test-regression-wake-dictation ()
  "Keep ordinary wake words intact and always advance the wake scan."
  (let ((audio-cpp-wake-words '("okay" "ok"))
        (audio-cpp-wake-word-commands t)
        (audio-cpp-extra-commands nil)
        (audio-cpp-corrections nil)
        (audio-cpp-corrections-learned nil)
        (parser (symbol-function 'audio-cpp--find-commands)))
    (dolist (text '("okay this is ordinary dictation"
                    "we are okay with that"
                    "okay we are okay with that ok fine"
                    "okay okay ok fine"))
      (let ((calls 0))
        (cl-letf (((symbol-function 'audio-cpp--find-commands)
                   (lambda (after)
                     (when (> (cl-incf calls) 8)
                       (ert-fail "Wake scan failed to make progress"))
                     (funcall parser after))))
          (let ((pieces (audio-cpp--split-wake text)))
            (should (cl-every (lambda (piece) (eq (car piece) 'text))
                              pieces))
            (should (equal (mapconcat #'cdr pieces "") text)))
          (with-temp-buffer
            (let ((audio-cpp--last-dictation nil))
              (audio-cpp-insert-dictation text))
            (should (equal (buffer-string) text)))))))
  (let ((audio-cpp-wake-words '("okay" "ok"))
        (audio-cpp-wake-word-commands t))
    (should (equal (audio-cpp--split-wake "okay ordinary okay new line")
                   '((text . "okay") (text . " ordinary ")
                     (command . " new line"))))))

(ert-deftest audio-cpp-test-regression-zero-capture-commands ()
  "Dispatch every built-in zero-capture pattern with its calling convention."
  (let ((cases '(("go to top" beginning-of-buffer)
                 ("go to bottom" end-of-buffer)
                 ("go back" audio-cpp-cmd-go-back)
                 ("save" save-buffer)
                 ("undo" undo)
                 ("redo" audio-cpp-cmd-redo)
                 ("scratch that" audio-cpp-cmd-scratch)
                 ("paste" yank)
                 ("new line" newline)
                 ("new paragraph" audio-cpp-cmd-new-paragraph)
                 ("comment that" comment-line)
                 ("close buffer" kill-current-buffer)
                 ("other window" other-window)
                 ("what can i say" audio-cpp-what-can-i-say)
                 ("mark done" audio-cpp-cmd-mark-done)
                 ("toggle todo" audio-cpp-cmd-toggle-todo)
                 ("open agenda" org-agenda)))
        (audio-cpp-extra-commands nil))
    ;; Keep this table exhaustive when built-ins are added.
    (should (equal (sort (mapcar #'cadr cases) #'string-lessp)
                   (sort (cl-loop for (pattern function) in audio-cpp-commands
                                  when (zerop (regexp-opt-depth pattern))
                                  collect function)
                         #'string-lessp)))
    (pcase-dolist (`(,phrase ,function) cases)
      (ert-info ((format "Voice command: %s" phrase))
        (let ((interactive-p (commandp function)))
          ;; Only replace the handler's side effects, not the dispatcher.
          (cl-letf (((symbol-function function)
                     (if interactive-p
                         (lambda () (interactive) (insert "dispatched"))
                       (lambda () (insert "dispatched")))))
            (with-temp-buffer
              (should (audio-cpp-run-command-text phrase))
              (should (equal (buffer-string) "dispatched")))))))))

(ert-deftest audio-cpp-test-regression-noninteractive-builtins ()
  "Run real zero-argument handlers that are not interactive commands."
  (let ((org-todo-keywords '((sequence "TODO" "|" "DONE")))
        (org-use-fast-todo-selection nil))
    (with-temp-buffer
      (org-mode)
      (let ((audio-cpp--go-from (copy-marker (point-min)))
            (audio-cpp--last-dictation nil))
        (should (audio-cpp-run-command-text "new paragraph"))
        (should (equal (buffer-string) "\n\n"))
        (should (audio-cpp-run-command-text "go back"))
        (should (= (point) (point-min)))
        (erase-buffer)
        (insert "spoken")
        (setq audio-cpp--last-dictation
              (cons (copy-marker (point-min)) (copy-marker (point-max))))
        (should (audio-cpp-run-command-text "scratch that"))
        (should (equal (buffer-string) ""))
        (insert "* TODO Task\n")
        (goto-char (point-min))
        (should (audio-cpp-run-command-text "mark done"))
        (should (equal (org-get-todo-state) "DONE"))
        (should (audio-cpp-run-command-text "toggle todo"))
        (should-not (org-get-todo-state))))))

(ert-deftest audio-cpp-test-regression-custom-interactive-command ()
  "Preserve interactive argument gathering for custom no-capture commands."
  (let ((audio-cpp-extra-commands
         `(("custom test"
            ,(lambda (argument)
               (interactive (list "interactive argument"))
               (insert argument))
            "custom test"))))
    (with-temp-buffer
      (should (audio-cpp-run-command-text "custom test"))
      (should (equal (buffer-string) "interactive argument")))))

(ert-deftest audio-cpp-test-regression-scratch-marker-ownership ()
  "Reject foreign, mixed, dead, missing, and non-marker dictation bounds."
  (with-temp-buffer
    (insert "foreign text")
    (let ((foreign-start (copy-marker (point-min)))
          (foreign-end (copy-marker (point-max))))
      (with-temp-buffer
        (insert "keep this text")
        (let ((local-start (copy-marker (point-min)))
              (local-end (copy-marker (point-max))))
          (dolist (bounds (list (cons foreign-start foreign-end)
                                (cons local-start foreign-end)
                                (cons foreign-start local-end)
                                (cons (make-marker) local-end)
                                (cons local-start (make-marker))
                                (cons local-start nil)
                                (cons 1 local-end)))
            (let ((audio-cpp--last-dictation bounds))
              (should-error (audio-cpp-cmd-scratch) :type 'user-error)
              (should (equal (buffer-string) "keep this text"))))))
      (should (equal (buffer-string) "foreign text"))))
  (let (bounds)
    (with-temp-buffer
      (insert "dead")
      (setq bounds (cons (copy-marker 1) (copy-marker 5))))
    (with-temp-buffer
      (insert "keep")
      (let ((audio-cpp--last-dictation bounds))
        (should-error (audio-cpp-cmd-scratch) :type 'user-error)
        (should (equal (buffer-string) "keep"))))))

(ert-deftest audio-cpp-test-regression-switch-buffer-name ()
  "Honor spoken names with Consult installed; prompt only without a name."
  (let ((target (generate-new-buffer "*audio-cpp-switch-test*"))
        consulted)
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'consult-buffer)
                     (lambda () (setq consulted t))))
            (should (audio-cpp-run-command-text
                     (concat "switch to buffer " (buffer-name target))))
            (should (eq (current-buffer) target))
            (should-not consulted)
            (dolist (name '(nil ""))
              (setq consulted nil)
              (audio-cpp-cmd-switch-buffer name)
              (should consulted))))
      (kill-buffer target))))

(ert-deftest audio-cpp-test-regression-correct-autoload ()
  "Generate a usable autoload for the correction command."
  (require 'autoload)
  (let ((source (concat (file-name-sans-extension
                         (symbol-file 'audio-cpp-correct 'defun))
                        ".el")))
    (with-temp-buffer
      (autoload-generate-file-autoloads
       source (current-buffer)
       (expand-file-name "audio-cpp-autoloads.el" (file-name-directory source)))
      (goto-char (point-min))
      (should (search-forward "(autoload 'audio-cpp-correct " nil t)))))

(ert-deftest audio-cpp-test-regression-mode-lazy-require ()
  "Load the core when enabling the separately autoloaded hold mode."
  (let ((audio-cpp-mode nil)
        (audio-cpp-mode-map (make-sparse-keymap))
        (audio-cpp--bound-keys nil)
        (audio-cpp--press nil)
        (audio-cpp--typed-run nil)
        (original-require (symbol-function 'require))
        required)
    (cl-progv '(features) (list (remq 'audio-cpp features))
      (cl-letf (((symbol-function 'require)
                 (lambda (feature &rest arguments)
                   (if (eq feature 'audio-cpp)
                       (progn (setq required t) (provide feature))
                     (apply original-require feature arguments)))))
        (unwind-protect
            (progn
              (should-not (featurep 'audio-cpp))
              (audio-cpp-mode 1)
              (should required)
              (should (featurep 'audio-cpp)))
          (audio-cpp-mode -1))))))

(ert-deftest audio-cpp-test-regression-mode-disable-clears-timers ()
  "Cancel a pending second tap and make a late callback harmless."
  (let ((audio-cpp-mode t)
        (audio-cpp-mode-map (make-sparse-keymap))
        (audio-cpp--bound-keys nil)
        (audio-cpp--press nil)
        (audio-cpp--typed-run '(typed-run))
        (last-command-event 'f7)
        (now 0.0)
        (toggles 0)
        armed cancelled)
    (cl-letf (((symbol-function 'audio-cpp--hold-now) (lambda () now))
              ((symbol-function 'audio-cpp--recording-p) (lambda () nil))
              ((symbol-function 'input-pending-p) (lambda () nil))
              ((symbol-function 'run-at-time)
               (lambda (_seconds _repeat callback)
                 (let ((timer (list callback)))
                   (push timer armed)
                   timer)))
              ((symbol-function 'cancel-timer)
               (lambda (timer) (push timer cancelled))))
      (let ((toggle (lambda () (cl-incf toggles))))
        (audio-cpp--tap-or-hold toggle nil)
        (setq now 0.1)
        (audio-cpp--tap-or-hold toggle nil)
        (let* ((timer (audio-cpp--press-timer audio-cpp--press))
               (callback (car timer)))
          (should (= toggles 1))
          (audio-cpp-mode -1)
          (should (memq timer cancelled))
          (should-not audio-cpp--press)
          (should-not audio-cpp--typed-run)
          ;; Even a callback already dequeued before cancellation is inert.
          (funcall callback)
          (should (= toggles 1))
          (should-not audio-cpp--press)
          (should (= (length armed) 2)))))))

(provide 'audio-cpp-test)
;;; audio-cpp-test.el ends here
