;;; audio-cpp-hold.el --- Tap or hold voice keys for audio-cpp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Adapted from Earwig's earwig-hold.el, copyright (C) 2026 thndrbrrr,
;; GPL-3.0-or-later.

;; Author: Chetan Koneru <hadoopchetan@gmail.com>
;; Assisted-by: Gemini:gemini-4-argon
;; Assisted-by: Codex:GPT-6
;; URL: https://github.com/ChetanKoneru/audio-cpp.el

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.

;;; Commentary:
;;
;; Emacs never sees a key release, but holding a key repeats it.  This
;; tells a tap of a voice key from a hold: a tap toggles recording, a
;; hold records while held.  A push-to-talk key that types, such as the
;; space bar, still types when tapped; typed characters are taken back
;; once the repeats show it was held.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function audio-cpp--recording-p "audio-cpp" ())
(declare-function audio-cpp--toggle-recording "audio-cpp" (mode))
(declare-function audio-cpp-correct "audio-cpp-commands" (beg end correction &optional everywhere))

(defgroup audio-cpp-hold nil
  "Tap and hold voice keys for audio-cpp."
  :group 'audio-cpp
  :prefix "audio-cpp-hold-")

(defcustom audio-cpp-toggle-keys
  '(("<f7>" . dictate) ("<f8>" . command))
  "Keys that start and stop recording when tapped.
Each is (KEY . MODE), where MODE is `dictate' or `command'."
  :type '(alist :key-type (key :tag "Key")
                :value-type (choice (const dictate) (const command)))
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'audio-cpp--bind-keys)
           (audio-cpp--bind-keys))))

(defcustom audio-cpp-push-to-talk nil
  "Whether holding `audio-cpp-push-to-talk-keys' records while held."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'audio-cpp--bind-keys)
           (audio-cpp--bind-keys))))

(defcustom audio-cpp-push-to-talk-keys
  '(("SPC" . dictate) ("<f7>" . dictate) ("<f8>" . command))
  "Keys held down to record, as (KEY . MODE), for `audio-cpp-push-to-talk'."
  :type '(alist :key-type (key :tag "Key")
                :value-type (choice (const dictate) (const command)))
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'audio-cpp--bind-keys)
           (audio-cpp--bind-keys))))

(defcustom audio-cpp-correct-keys '("<f9>")
  "Keys that call `audio-cpp-correct'."
  :type '(repeat (key :tag "Key"))
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'audio-cpp--bind-keys)
           (audio-cpp--bind-keys))))

(defcustom audio-cpp-hold-initial-window 1.5
  "Seconds after a press within which its first repeat may arrive."
  :type 'number)

(defcustom audio-cpp-hold-repeat-max 0.2
  "Longest seconds between two auto-repeats of a held key."
  :type 'number)

(defcustom audio-cpp-hold-release-delay 0.3
  "Seconds without a repeat after which a held key counts as released."
  :type 'number)

(defcustom audio-cpp-hold-typing-repeats 4
  "Repeats that confirm a typing push-to-talk key is held, not tapped."
  :type 'natnum)

(defcustom audio-cpp-hold-debug nil
  "Whether to log voice-key timing to *Messages*."
  :type 'boolean)

(cl-defstruct (audio-cpp--press (:constructor audio-cpp--make-press))
  "A key press being followed to tell a tap from a hold."
  key last (repeats 0) held on-release timer typed)

(defvar audio-cpp--press nil "The press being followed, if any.")
(defvar audio-cpp--typed-run nil
  "(START END TIME) of what a typing push-to-talk key just typed.")

(defvar audio-cpp-mode-map (make-sparse-keymap)
  "Keymap for `audio-cpp-mode'.")

(defvar audio-cpp--bound-keys nil
  "The (KEY . COMMAND) bindings `audio-cpp--bind-keys' made.")

(defun audio-cpp--this-key ()
  "Return a key description of the current key event, or nil."
  (when (or (characterp last-command-event)
            (symbolp last-command-event))
    (key-description (vector last-command-event))))

(defun audio-cpp--key-mode (keys)
  "Return the mode for the current key in KEYS."
  (let ((key (audio-cpp--this-key)))
    (and key (cdr (assoc-string key keys)))))

(defun audio-cpp--bind-keys ()
  "Bind the configured voice keys in `audio-cpp-mode-map'."
  (pcase-dolist (`(,key . ,command) audio-cpp--bound-keys)
    (when (eq (lookup-key audio-cpp-mode-map (kbd key)) command)
      (define-key audio-cpp-mode-map (kbd key) nil)))
  (setq audio-cpp--bound-keys nil)
  (dolist (binding (append
                    (and audio-cpp-push-to-talk
                         (mapcar (lambda (entry)
                                   (cons (car entry) #'audio-cpp--voice-key-dispatch))
                                 audio-cpp-push-to-talk-keys))
                    (mapcar (lambda (entry)
                              (cons (car entry) #'audio-cpp--voice-key-dispatch))
                            audio-cpp-toggle-keys)
                    (mapcar (lambda (key)
                              (cons key #'audio-cpp-correct))
                            audio-cpp-correct-keys)))
    (define-key audio-cpp-mode-map (kbd (car binding)) (cdr binding))
    (push binding audio-cpp--bound-keys)))

;;;###autoload
(define-minor-mode audio-cpp-mode
  "Minor mode for tap-to-talk and push-to-talk with audio-cpp."
  :global t
  :keymap audio-cpp-mode-map
  :group 'audio-cpp
  (if audio-cpp-mode
      (progn
        (require 'audio-cpp)
        (audio-cpp--bind-keys))
    (unwind-protect
        (audio-cpp--hold-release)
      (audio-cpp--clear-typed-run)
      (pcase-dolist (`(,key . ,command) audio-cpp--bound-keys)
        (when (eq (lookup-key audio-cpp-mode-map (kbd key)) command)
          (define-key audio-cpp-mode-map (kbd key) nil)))
      (setq audio-cpp--bound-keys nil))))

(defun audio-cpp--hold-now ()
  "Return the current time in seconds."
  (float-time))

(defun audio-cpp--hold-log (now)
  "Log the time since the previous press at NOW, when debugging."
  (when (and audio-cpp-hold-debug audio-cpp--press)
    (let ((inhibit-message t))
      (message "audio-cpp hold: %s after %d ms"
               (key-description (vector last-command-event))
               (round (* 1000 (- now (audio-cpp--press-last audio-cpp--press))))))))

(defun audio-cpp--hold-repeat-p (now)
  "Return non-nil when the current press at NOW repeats the press followed."
  (let ((press audio-cpp--press))
    (and press
         (equal (audio-cpp--press-key press) last-command-event)
         (or (audio-cpp--press-held press)
             (< (- now (audio-cpp--press-last press))
                (if (zerop (audio-cpp--press-repeats press))
                    audio-cpp-hold-initial-window
                  audio-cpp-hold-repeat-max))))))

(defun audio-cpp--hold-end ()
  "Stop following the press."
  (when audio-cpp--press
    (when (audio-cpp--press-timer audio-cpp--press)
      (cancel-timer (audio-cpp--press-timer audio-cpp--press)))
    (setq audio-cpp--press nil))
  (audio-cpp--clear-typed-run))

(defun audio-cpp--clear-typed-run ()
  "Release the marker tracking a typing push-to-talk run."
  (when (markerp (car-safe audio-cpp--typed-run))
    (set-marker (car audio-cpp--typed-run) nil))
  (setq audio-cpp--typed-run nil))

(defun audio-cpp--hold-arm (seconds function)
  "Call FUNCTION in SECONDS unless the press is followed up before."
  (let ((press audio-cpp--press))
    (when (audio-cpp--press-timer press)
      (cancel-timer (audio-cpp--press-timer press)))
    (setf (audio-cpp--press-timer press) (run-at-time seconds nil function))))

(defun audio-cpp--hold-released ()
  "The key was let go: stop a recording its hold started."
  (if (and audio-cpp--press (input-pending-p))
      (audio-cpp--hold-arm audio-cpp-hold-release-delay
                           #'audio-cpp--hold-released)
    (audio-cpp--hold-release)))

(defun audio-cpp--hold-release ()
  "Stop following the press and any recording it started."
  (let ((on-release (and audio-cpp--press
                         (audio-cpp--press-held audio-cpp--press)
                         (audio-cpp--press-on-release audio-cpp--press))))
    (audio-cpp--hold-end)
    (when (and on-release (audio-cpp--recording-p))
      (funcall on-release))))

(defun audio-cpp--repeated (now)
  "Count a repeat of the current press at NOW."
  (cl-incf (audio-cpp--press-repeats audio-cpp--press))
  (setf (audio-cpp--press-last audio-cpp--press) now)
  (audio-cpp--hold-arm audio-cpp-hold-release-delay #'audio-cpp--hold-released))

;;;; Tap or hold

(defun audio-cpp--tap-or-hold (toggle push-to-talk)
  "Call TOGGLE for a fresh press, then tell a tap from a hold.
With PUSH-TO-TALK, a hold stops recording on release."
  (let ((now (audio-cpp--hold-now))
        (press audio-cpp--press))
    (audio-cpp--hold-log now)
    (if (audio-cpp--hold-repeat-p now)
        (if (or push-to-talk (audio-cpp--press-held press)
                (> (audio-cpp--press-repeats press) 0))
            (progn
              (setf (audio-cpp--press-held press) t)
              (audio-cpp--repeated now))
          (cl-incf (audio-cpp--press-repeats press))
          (setf (audio-cpp--press-last press) now)
          (audio-cpp--hold-arm audio-cpp-hold-repeat-max
                               (lambda () (audio-cpp--toggle-tapped toggle))))
      (audio-cpp--hold-end)
      (let ((recording (audio-cpp--recording-p)))
        (funcall toggle)
        (setq audio-cpp--press
              (audio-cpp--make-press
               :key last-command-event :last now
               :on-release (and push-to-talk (not recording)
                                (audio-cpp--recording-p) toggle)))
        (audio-cpp--hold-arm audio-cpp-hold-initial-window
                             #'audio-cpp--hold-end)))))

(defun audio-cpp--toggle-tapped (toggle)
  "No repeat followed: the press was a second tap, so call TOGGLE."
  (when audio-cpp--press
    (if (input-pending-p)
        (audio-cpp--hold-arm audio-cpp-hold-repeat-max
                             (lambda () (audio-cpp--toggle-tapped toggle)))
      (let ((key (audio-cpp--press-key audio-cpp--press))
            (last (audio-cpp--press-last audio-cpp--press)))
        (audio-cpp--hold-end)
        (condition-case err
            (funcall toggle)
          (error (message "%s" (error-message-string err))))
        (when key
          (setq audio-cpp--press (audio-cpp--make-press :key key :last last))
          (audio-cpp--hold-arm audio-cpp-hold-initial-window
                               #'audio-cpp--hold-end))))))

;;;; Push to talk

(defun audio-cpp--push-to-talk-held (mode)
  "The key is held: record for MODE until release, unless already recording."
  (let ((press audio-cpp--press))
    (setf (audio-cpp--press-held press) t)
    (unless (audio-cpp--recording-p)
      (audio-cpp--toggle-recording mode)
      (when (audio-cpp--recording-p)
        (setf (audio-cpp--press-on-release press)
              (lambda () (audio-cpp--toggle-recording mode)))))))

(defun audio-cpp--push-to-talk (mode keys)
  "Record for MODE while the push-to-talk key KEYS is held."
  (if (audio-cpp--typing-command-p (audio-cpp--typing-fallback keys))
      (audio-cpp--push-to-talk-typing mode keys)
    (let ((now (audio-cpp--hold-now)))
      (audio-cpp--hold-log now)
      (if (audio-cpp--hold-repeat-p now)
          (progn
            (unless (audio-cpp--press-held audio-cpp--press)
              (audio-cpp--push-to-talk-held mode))
            (audio-cpp--repeated now))
        (audio-cpp--hold-end)
        (setq audio-cpp--press (audio-cpp--make-press
                                :key last-command-event :last now))
        (audio-cpp--hold-arm audio-cpp-hold-initial-window
                             #'audio-cpp--hold-end)))))

;;;; Push to talk with a key that types

(defun audio-cpp--typing-command-p (command)
  "Return non-nil when COMMAND types the key pressed."
  (and (symbolp command)
       (string-suffix-p "self-insert-command" (symbol-name command))))

(defun audio-cpp--typing-fallback (keys)
  "Return what KEYS run without `audio-cpp-mode'."
  (let ((audio-cpp-mode nil))
    (key-binding (if (stringp keys) (kbd keys) keys) t)))

(defun audio-cpp--typing-run (command)
  "Run COMMAND for the key pressed; flush provisional text first."
  (when command
    (setq this-command command)
    (when (fboundp 'audio-cpp-live-flush)
      (audio-cpp-live-flush))
    (prog1 (point)
      (call-interactively command))))

(defun audio-cpp--typing-typed (before now)
  "Note the character typed at BEFORE at time NOW in `audio-cpp--typed-run'."
  (let ((run audio-cpp--typed-run))
    (unless (and run
                 (eq (marker-buffer (nth 0 run)) (current-buffer))
                 (eql (nth 1 run) before)
                 (< (- now (nth 2 run)) audio-cpp-hold-initial-window))
      (audio-cpp--clear-typed-run)
      (setq run (list (copy-marker before) nil nil)))
    (setf (nth 1 run) (point)
          (nth 2 run) now)
    (setq audio-cpp--typed-run run)))

(defun audio-cpp--typing-held (mode)
  "The typing key is held: take back what it typed and record for MODE."
  (let ((run audio-cpp--typed-run))
    (when (and run
               (eq (marker-buffer (nth 0 run)) (current-buffer))
               (eql (nth 1 run) (point))
               (characterp last-command-event)
               (string-match-p
                (concat "\\`" (regexp-quote (string last-command-event)) "+\\'")
                (buffer-substring-no-properties (nth 0 run) (point))))
      (delete-region (nth 0 run) (point)))
    (audio-cpp--clear-typed-run)
    (audio-cpp--push-to-talk-held mode)))

(defun audio-cpp--push-to-talk-typing (mode keys)
  "Type with the push-to-talk key KEYS; held, record for MODE until release."
  (let ((now (audio-cpp--hold-now))
        (fallback (audio-cpp--typing-fallback keys))
        (press audio-cpp--press))
    (audio-cpp--hold-log now)
    (cond
     ((and press (audio-cpp--press-typed press)
           (audio-cpp--press-held press)
           (audio-cpp--hold-repeat-p now))
      (audio-cpp--repeated now))
     ((or (not (audio-cpp--typing-command-p fallback))
          buffer-read-only
          (minibufferp)
          (audio-cpp--recording-p))
      (audio-cpp--typing-run fallback))
     ((and press (audio-cpp--press-typed press) (audio-cpp--hold-repeat-p now))
      (audio-cpp--typing-typed (audio-cpp--typing-run fallback) now)
      (cl-incf (audio-cpp--press-typed press))
      (audio-cpp--repeated now)
      (when (>= (audio-cpp--press-repeats press)
                audio-cpp-hold-typing-repeats)
        (audio-cpp--typing-held mode)))
     (t
      (audio-cpp--hold-end)
      (audio-cpp--typing-typed (audio-cpp--typing-run fallback) now)
      (setq audio-cpp--press (audio-cpp--make-press
                              :key last-command-event :last now :typed 1))
      (audio-cpp--hold-arm audio-cpp-hold-initial-window
                           #'audio-cpp--hold-end)))))

;;;; Voice key dispatch

(defun audio-cpp--voice-key (mode)
  "Handle a voice key for MODE, telling a tap from a hold."
  (let* ((key (audio-cpp--this-key))
         (toggle (audio-cpp--key-mode audio-cpp-toggle-keys))
         (push (and audio-cpp-push-to-talk
                    (audio-cpp--key-mode audio-cpp-push-to-talk-keys)))
         (mode (or push toggle mode))
         (toggle-fn (lambda () (audio-cpp--toggle-recording mode))))
    (cond
     ((and push toggle key)
      (if (audio-cpp--typing-command-p (audio-cpp--typing-fallback key))
          (audio-cpp--push-to-talk-typing mode key)
        (audio-cpp--tap-or-hold toggle-fn t)))
     ((and push key)
      (audio-cpp--push-to-talk mode key))
     (toggle
      (audio-cpp--tap-or-hold toggle-fn nil))
     (t
      (audio-cpp--toggle-recording mode)))))

(defun audio-cpp--voice-key-dispatch ()
  "Handle the voice key pressed, for `audio-cpp-mode'."
  (interactive)
  (audio-cpp--voice-key 'dictate))

(provide 'audio-cpp-hold)
;;; audio-cpp-hold.el ends here
