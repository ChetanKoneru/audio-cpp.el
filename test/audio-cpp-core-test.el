;;; audio-cpp-core-test.el --- Core regression tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Assisted-by: Codex:GPT-6
;;
;; This file is not part of GNU Emacs.
;;
;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;;
;; Regression tests for request resource isolation and live transcription.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'audio-cpp)

(defconst audio-cpp-core-test--avf-output
  "[AVFoundation indev @ 0x1] AVFoundation video devices:
[AVFoundation indev @ 0x1] [0] FaceTime HD Camera
[AVFoundation indev @ 0x1] [1] Capture screen 0
[AVFoundation indev @ 0x1] AVFoundation audio devices:
[AVFoundation indev @ 0x1] [0] ZoomAudioDevice
[AVFoundation indev @ 0x1] [1] MacBook Pro Microphone
[AVFoundation indev @ 0x1] [2] Microsoft Teams Audio
[in#0 @ 0x2] Error opening input: Input/output error
Error opening input file .")

(ert-deftest audio-cpp-core-parse-avfoundation-devices ()
  (should (equal (audio-cpp--parse-avfoundation-devices
                  audio-cpp-core-test--avf-output)
                 '("ZoomAudioDevice" "MacBook Pro Microphone"
                   "Microsoft Teams Audio")))
  (should (null (audio-cpp--parse-avfoundation-devices ""))))

(ert-deftest audio-cpp-core-parse-dshow-devices ()
  (should (equal (audio-cpp--parse-dshow-devices
                  "[dshow @ 0x1] \"Integrated Camera\" (video)
[dshow @ 0x1]   Alternative name \"@device_pnp_x\"
[dshow @ 0x1] \"Microphone (USB Audio)\" (audio)
[dshow @ 0x1] \"Stereo Mix (Realtek)\" (audio)")
                 '("Microphone (USB Audio)" "Stereo Mix (Realtek)"))))

(ert-deftest audio-cpp-core-select-input-device-stores-name ()
  (let ((audio-cpp-input-format "avfoundation")
        (audio-cpp-input-device ":0")
        (audio-cpp-ffmpeg-program "/bin/sh"))
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest _)
                 (insert audio-cpp-core-test--avf-output)
                 1))
              ((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (should (equal (mapcar #'car collection)
                                '("ZoomAudioDevice" "MacBook Pro Microphone"
                                  "Microsoft Teams Audio")))
                 "MacBook Pro Microphone")))
      (call-interactively #'audio-cpp-select-input-device)
      (should (equal audio-cpp-input-device ":MacBook Pro Microphone"))
      (should (equal (audio-cpp-select-input-device "ZoomAudioDevice")
                     ":ZoomAudioDevice"))
      (should-error (audio-cpp-select-input-device "Nope")
                    :type 'user-error))))

(ert-deftest audio-cpp-core-select-input-device-dshow-prefix ()
  (let ((audio-cpp-input-format "dshow")
        (audio-cpp-input-device nil)
        (audio-cpp-ffmpeg-program "/bin/sh"))
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest _)
                 (insert "[dshow @ 0x1] \"Microphone (USB Audio)\" (audio)")
                 1)))
      (audio-cpp-select-input-device "Microphone (USB Audio)")
      (should (equal audio-cpp-input-device "audio=Microphone (USB Audio)")))))
(ert-deftest audio-cpp-core-auth-configs-are-request-local ()
  (let ((next 0)
        (existing nil)
        (audio-cpp-api-key "test-key")
        (audio-cpp--auth-config-file nil)
        first second)
    (cl-letf (((symbol-function 'make-temp-file)
               (lambda (&rest _args)
                 (setq next (1+ next))
                 (let ((path (format "/mock/audio-cpp-curl-%d.conf" next)))
                   (push path existing)
                   path)))
              ((symbol-function 'write-region)
               (lambda (&rest _args) nil))
              ((symbol-function 'file-exists-p)
               (lambda (path) (member path existing)))
              ((symbol-function 'delete-file)
               (lambda (path) (setq existing (delete path existing))))
              ((symbol-function 'audio-cpp--model-id)
               (lambda (&optional _model) "resolved-model")))
      (let* ((first-command
              (audio-cpp--transcription-command "/tmp/first.wav" nil nil t))
             (second-command
              (audio-cpp--transcription-command "/tmp/second.wav" nil nil t)))
        (setq first (cadr (member "--config" first-command))
              second (cadr (member "--config" second-command)))
        (should first)
        (should second)
        (should-not (equal first second))
        (audio-cpp--cleanup-auth-config first)
        (should-not (member first existing))
        (should (member second existing))
        (audio-cpp--cleanup-auth-config second)
        (should-not existing)))))

(ert-deftest audio-cpp-core-model-resolution-precedes-auth-allocation ()
  (let ((order nil)
        (next 0)
        (existing nil)
        (audio-cpp-api-key "test-key")
        (audio-cpp--auth-config-file nil))
    (cl-letf (((symbol-function 'audio-cpp--model-id)
               (lambda (&optional _model)
                 (push 'model order)
                 (let ((discovery-file
                        (cadr (audio-cpp--auth-headers t))))
                   (audio-cpp--cleanup-auth-config discovery-file)
                   (push 'discovery-cleanup order))
                 "resolved-model"))
              ((symbol-function 'make-temp-file)
               (lambda (&rest _args)
                 (setq next (1+ next))
                 (let ((path (format "/mock/audio-cpp-curl-%d.conf" next)))
                   (push 'auth order)
                   (push path existing)
                   path)))
              ((symbol-function 'write-region)
               (lambda (&rest _args) nil))
              ((symbol-function 'file-exists-p)
               (lambda (path) (member path existing)))
              ((symbol-function 'delete-file)
               (lambda (path) (setq existing (delete path existing)))) )
      (let* ((command
              (audio-cpp--transcription-command "/tmp/audio.wav" nil nil t))
             (auth-file (cadr (member "--config" command))))
        (should (equal (nreverse order)
                       '(model auth discovery-cleanup auth)))
        (should (equal existing (list auth-file)))
        (audio-cpp--cleanup-auth-config auth-file)
        (should-not existing)))))

(ert-deftest audio-cpp-core-recording-error-cleans-session-state ()
  (dolist (failure '(ffmpeg-validation process-creation))
    (let ((deleted nil)
          (original-file-exists-p (symbol-function 'file-exists-p))
          (original-delete-file (symbol-function 'delete-file))
          (audio-cpp--session-temp-file nil)
          (audio-cpp--session-temp-owned nil)
          (audio-cpp--input-file nil)
          (audio-cpp--point-buffer nil)
          (audio-cpp--marker nil)
          (audio-cpp--last-error nil)
          (audio-cpp-insert-text-at-point nil)
          (audio-cpp-show-progress-in-mode-line nil))
      (cl-letf (((symbol-function 'audio-cpp--prepare-temp-file)
                 (lambda ()
                   (setq audio-cpp--session-temp-file "/mock/session.wav"
                         audio-cpp--session-temp-owned t)
                   "/mock/session.wav"))
                ((symbol-function 'audio-cpp--record-command)
                 (lambda (_file)
                   (if (eq failure 'ffmpeg-validation)
                       (user-error "mock FFmpeg validation failure")
                     '("ffmpeg"))))
                ((symbol-function 'make-process)
                 (lambda (&rest _args)
                   (error "mock process creation failure")))
                ((symbol-function 'file-exists-p)
                 (lambda (path)
                   (if (equal path "/mock/session.wav")
                       t
                     (funcall original-file-exists-p path))))
                ((symbol-function 'delete-file)
                 (lambda (path)
                   (if (equal path "/mock/session.wav")
                       (setq deleted path)
                     (funcall original-delete-file path)))))
        (should-error (audio-cpp--record-audio))
        (should (equal deleted "/mock/session.wav"))
        (should-not audio-cpp--session-temp-file)
        (should-not audio-cpp--session-temp-owned)))))

(ert-deftest audio-cpp-core-live-final-reconciles-only-after-wake-command ()
  (with-temp-buffer
    (setq audio-cpp--marker (point-marker)
          audio-cpp--live-provisional ""
          audio-cpp--live-raw-committed ""
          audio-cpp--live-inline-inserted nil
          audio-cpp--live-commit-start nil)
    (let ((audio-cpp-insert-text-at-point t)
          (audio-cpp-live-inline t)
          (command-runs 0))
      (cl-letf (((symbol-function 'audio-cpp--split-wake)
                 (lambda (text)
                   (if (equal text "wake command")
                       (list (cons 'command text))
                     (list (cons 'text text)))))
                ((symbol-function 'audio-cpp-insert-dictation)
                 (lambda (text)
                   (if (equal text "wake command")
                       (setq command-runs (1+ command-runs))
                     (insert text))))
                ((symbol-function 'run-at-time)
                 (lambda (&rest _args) nil)))
        (unwind-protect
            (progn
              (setq audio-cpp--live-provisional "wake command")
              (audio-cpp--live-commit-provisional)
              (audio-cpp--live-note-done "Wake command suffix")
              (should (= command-runs 1))
              (should (equal (buffer-string) " suffix")))
          (audio-cpp--live-hide-provisional)
          (when (markerp audio-cpp--live-command-boundary)
            (set-marker audio-cpp--live-command-boundary nil))
          (when (markerp audio-cpp--live-commit-start)
            (set-marker audio-cpp--live-commit-start nil))
          (set-marker audio-cpp--marker nil))))))

(ert-deftest audio-cpp-core-sentinel-cleans-only-its-request-auth-file ()
  (let ((existing '("/mock/request.conf" "/mock/unrelated.conf"))
        (audio-cpp--auth-config-file "/mock/unrelated.conf")
        (audio-cpp--session-temp-file nil)
        (audio-cpp--session-temp-owned nil)
        (audio-cpp--marker nil)
        (audio-cpp--last-error nil)
        (audio-cpp-show-progress-in-mode-line nil)
        (audio-cpp--stdout-buffer-name "*audio-cpp-core-stdout*")
        (audio-cpp--stderr-buffer-name "*audio-cpp-core-stderr*"))
    (cl-letf (((symbol-function 'file-exists-p)
               (lambda (path) (member path existing)))
              ((symbol-function 'delete-file)
               (lambda (path) (setq existing (delete path existing))))
              ((symbol-function 'audio-cpp--finish-transcription)
               (lambda () nil)))
      (audio-cpp--transcription-sentinel nil "killed\\n" "/mock/request.conf")
      (should-not (member "/mock/request.conf" existing))
      (should (member "/mock/unrelated.conf" existing))
      (should (equal audio-cpp--auth-config-file "/mock/unrelated.conf")))))

(ert-deftest audio-cpp-core-terminal-newlines-default-to-spaces ()
  (should (eq audio-cpp-terminal-newline-policy 'space))
  (should (equal (audio-cpp--sanitize-terminal-text "one\ntwo\rthree\r\nfour")
                 "one two three four"))
  (let ((audio-cpp-terminal-newline-policy 'keep))
    (should (equal (audio-cpp--sanitize-terminal-text "one\ntwo\r\nthree")
                   "one\ntwo\nthree"))))

(ert-deftest audio-cpp-core-command-surface ()
  "Expose the main workflows and keep old Lisp entry points callable."
  (dolist (command '(audio-cpp-run audio-cpp-file audio-cpp-run-command
                     audio-cpp-correct audio-cpp-speak audio-cpp-mode))
    (should (commandp command)))
  (dolist (function '(audio-cpp-run-details audio-cpp-file-details
                      audio-cpp-run-live audio-cpp-dictate audio-cpp-command
                      audio-cpp-speak-region audio-cpp-live-flush))
    (should (fboundp function))
    (should-not (commandp function))))

(ert-deftest audio-cpp-core-model-cache-is-per-server ()
  (let ((audio-cpp--model-mode-cache nil)
        (audio-cpp-model "shared-id")
        (audio-cpp-baseurl "http://first.test"))
    (cl-letf (((symbol-function 'audio-cpp--fetch-model-entries)
               (lambda ()
                 `(((id . "shared-id")
                    (mode . ,(if (equal audio-cpp-baseurl "http://first.test")
                                 "streaming" "offline")))))))
      (should (equal (audio-cpp--model-mode) "streaming"))
      (setq audio-cpp-baseurl "http://second.test")
      (should (equal (audio-cpp--model-mode) "offline")))))

(ert-deftest audio-cpp-core-live-separate-buffer-delivers-once ()
  (with-temp-buffer
    (let ((audio-cpp-live-inline nil)
          (audio-cpp-insert-text-at-point t)
          (audio-cpp--marker (point-marker))
          (audio-cpp--live-text "")
          (audio-cpp--live-provisional "")
          (audio-cpp--live-raw-committed "")
          (audio-cpp--command-request nil)
          (audio-cpp-after-transcription-hook nil)
          (audio-cpp-after-insert-hook nil))
      (cl-letf (((symbol-function 'audio-cpp--live-display) #'ignore)
                ((symbol-function 'audio-cpp--cleanup-live) #'ignore)
                ((symbol-function 'audio-cpp--buffer-string-safe)
                 (lambda (_) "")))
        (audio-cpp--live-handle-event
         '((type . "transcript.text.done") (text . "hello")))
        (should (equal (buffer-string) ""))
        (audio-cpp--live-sentinel nil "finished\n")
        (should (equal (buffer-string) "hello"))))))

(ert-deftest audio-cpp-core-live-inline-runs-hooks ()
  (with-temp-buffer
    (let* ((audio-cpp-live-inline t)
           (audio-cpp-insert-text-at-point t)
           (audio-cpp--marker (point-marker))
           (audio-cpp--live-commit-start nil)
           (audio-cpp--live-provisional "hello")
           (audio-cpp--live-raw-committed "")
           (audio-cpp--live-overlay nil)
           (audio-cpp--live-settle-timer nil)
           (audio-cpp--live-input-process nil)
           (calls 0)
           (audio-cpp-after-transcription-hook
            (list (lambda () (upcase-region (point-min) (point-max)))))
           (audio-cpp-after-insert-hook (list (lambda () (cl-incf calls)))))
      (audio-cpp--live-commit-provisional)
      (should (equal (buffer-string) "HELLO"))
      (should (= calls 1)))))

(provide 'audio-cpp-core-test)
;;; audio-cpp-core-test.el ends here
