;;; audio-cpp-commands.el --- Voice commands and dictation for audio-cpp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 audio-cpp.el contributors.
;; Portions adapted from Earwig (https://github.com/thndrbrrr/earwig),
;; copyright (C) 2026 thndrbrrr, GPL-3.0-or-later.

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
;; Dictation cleanup, learned corrections, wake-word commands, a small
;; verb-and-target editing grammar, formatting, replacing, movement,
;; Org/Markdown headings and lists, Emacs commands, and custom regexp
;; commands.  `audio-cpp.el' calls `audio-cpp-insert-dictation' for
;; ordinary dictation and `audio-cpp-run-command-text' for a recording
;; made with a command key.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'thingatpt)
(require 'imenu)

(declare-function markdown-code-block-at-pos "ext:markdown-mode" (pos))
(declare-function org-insert-heading-respect-content "org" (&optional invisible-ok))
(declare-function org-insert-subheading "org" (arg))
(declare-function org-insert-item "org-list" (&optional checkbox))
(declare-function org-indent-item "org-list" ())
(declare-function org-in-item-p "org-list" ())
(declare-function org-at-item-checkbox-p "org-list" ())
(declare-function org-todo "org" (&optional arg))
(declare-function org-schedule "org" (arg &optional time))
(declare-function org-agenda "org-agenda" (&optional arg keys restriction))
(declare-function org-agenda-todo "org-agenda" (&optional arg))
(declare-function org-agenda-schedule "org-agenda" (arg &optional time))
(declare-function org-read-date "org"
  (&optional with-time to-time from-string prompt default-time default-input inactive))
(defvar org-emph-re)
(defvar org-verbatim-re)

(defgroup audio-cpp-commands nil
  "Voice commands and dictation cleanup for audio-cpp."
  :group 'audio-cpp
  :prefix "audio-cpp-")

(defcustom audio-cpp-wake-words '("okay" "ok")
  "Words that introduce a command while dictating."
  :type '(repeat string)
  :group 'audio-cpp-commands)

(defcustom audio-cpp-wake-word-commands t
  "Whether to run commands after `audio-cpp-wake-words' while dictating.
A pause, a wake word, and a command keeps dictation going around it."
  :type 'boolean
  :group 'audio-cpp-commands)

(defcustom audio-cpp-chain-words '("and then")
  "Words between commands that run one after another."
  :type '(repeat string)
  :group 'audio-cpp-commands)

(defcustom audio-cpp-cancel-words '("cancel" "never mind" "nevermind")
  "Words that, said last, cancel a voice command."
  :type '(repeat string)
  :group 'audio-cpp-commands)

(defcustom audio-cpp-corrections nil
  "Your own corrections, as (WRONG . RIGHT) pairs.
Matched as whole words, ignoring case, against every dictation."
  :type '(repeat (cons string string))
  :group 'audio-cpp-commands)

(defcustom audio-cpp-corrections-commands nil
  "Corrections used only for command text, as (WRONG . RIGHT) pairs."
  :type '(repeat (cons string string))
  :group 'audio-cpp-commands)

(defcustom audio-cpp-corrections-learned nil
  "Corrections learned with `audio-cpp-correct', as (WRONG . RIGHT) pairs.
Use `audio-cpp-save-corrections' or Customize to keep them."
  :type '(repeat (cons string string))
  :group 'audio-cpp-commands)

(defcustom audio-cpp-corrections-autosave nil
  "Whether `audio-cpp-correct' saves learned corrections immediately."
  :type 'boolean
  :group 'audio-cpp-commands)

(defcustom audio-cpp-extra-commands nil
  "Voice commands of your own, as (PATTERN FUNCTION HELP).
PATTERN is matched against the whole command, ignoring case and
punctuation.  FUNCTION receives the regexp groups as arguments.  When
PATTERN has none, commands are called interactively and other functions
are called without arguments.  These are tried before built-in commands."
  :type '(repeat (list (regexp :tag "Pattern")
                       (function :tag "Function")
                       (string :tag "Help")))
  :risky t
  :group 'audio-cpp-commands)

(defcustom audio-cpp-confirm-run-command t
  "Whether \"run command NAME\" asks for confirmation before running.
Commands listed in `audio-cpp-safe-commands' run without prompting."
  :type 'boolean
  :group 'audio-cpp-commands)

(defcustom audio-cpp-safe-commands nil
  "Commands that \"run command NAME\" may execute without confirmation."
  :type '(repeat function)
  :risky t
  :group 'audio-cpp-commands)

(defcustom audio-cpp-log-commands nil
  "Whether to log each voice command to *Messages*."
  :type 'boolean
  :group 'audio-cpp-commands)

(defcustom audio-cpp-format-dictation t
  "Whether corrections and spoken structure apply to dictation."
  :type 'boolean
  :group 'audio-cpp-commands)

(defvar audio-cpp--last-dictation nil
  "Markers (START . END) around the last dictation inserted.")
(defvar audio-cpp-raw-command nil
  "The text of the voice command currently running, punctuation included.")
(defvar audio-cpp--go-from nil
  "Marker to where point was before the last spoken move.")
(defvar audio-cpp--last-word-target nil
  "State for \"next one\" and \"previous one\".")

;;;; Corrections

(defun audio-cpp--correction-regexp (wrong)
  "Return a regexp matching the whole phrase WRONG."
  (let ((phrase (string-trim wrong)))
    (concat (if (string-match-p "\\`[[:word:]_]" phrase) "\\_<" "\\B")
            (mapconcat #'regexp-quote
                       (split-string phrase "[ \t]+" t)
                       "[[:space:]]+")
            (if (string-match-p "[[:word:]_]\\'" phrase) "\\_>" "\\B"))))

(defun audio-cpp--match-case (old new)
  "Return NEW in the case of OLD, roughly."
  (cond
   ((and (string= old (upcase old))
         (not (string= old (downcase old))))
    (upcase new))
   ((and (not (string-empty-p old))
         (let ((first (aref old 0)))
           (and (>= first ?A) (<= first ?Z))))
    (capitalize new))
   (t new)))

(defun audio-cpp-apply-corrections (text &optional commands)
  "Apply corrections to TEXT.
Use command corrections too when COMMANDS is non-nil."
  (if (not audio-cpp-format-dictation)
      text
    (let ((case-fold-search t))
      (dolist (pair (append audio-cpp-corrections-learned
                          (when commands audio-cpp-corrections-commands)
                          audio-cpp-corrections))
      (let ((wrong (car pair))
            (right (cdr pair)))
        (when (and (stringp wrong) (stringp right)
                   (not (string-empty-p wrong)))
          (setq text
                (replace-regexp-in-string
                 (audio-cpp--correction-regexp wrong)
                 (lambda (match)
                   (audio-cpp--match-case
                    (substring-no-properties match) right))
                 text t t))))))
    text))

;;;###autoload
(defun audio-cpp-correct (beg end correction &optional everywhere)
  "Replace text from BEG to END with CORRECTION and learn the correction.
With EVERYWHERE, also fix every other occurrence in the buffer."
  (interactive
   (let* ((region (and (use-region-p)
                       (cons (region-beginning) (region-end))))
          (bounds (or region (bounds-of-thing-at-point 'word))))
     (unless bounds
       (user-error "Put point after a word, or select the text to correct"))
     (list (car bounds) (cdr bounds)
           (read-string (format "Correct `%s' to: "
                                (buffer-substring-no-properties
                                 (car bounds) (cdr bounds))))
           current-prefix-arg)))
  (barf-if-buffer-read-only)
  (unless (and (stringp correction) (not (string-empty-p (string-trim correction))))
    (user-error "No correction given"))
  (when (= beg end)
    (user-error "Select text to correct"))
  (let ((wrong (buffer-substring-no-properties beg end))
        (right (string-trim correction))
        (start (copy-marker beg))
        (finish (copy-marker end t)))
    (undo-boundary)
    (unwind-protect
        (progn
          (when everywhere
            (save-excursion
              (goto-char (point-min))
              (let ((regexp (audio-cpp--correction-regexp wrong))
                    (case-fold-search t))
                (while (re-search-forward regexp nil t)
                  ;; Replace the selected occurrence separately and literally.
                  (unless (and (< (match-beginning 0) finish)
                               (> (match-end 0) start))
                    (replace-match
                     (audio-cpp--match-case (match-string-no-properties 0) right)
                     t t))))))
          (goto-char start)
          (delete-region start finish)
          (insert right)
          (push (cons (downcase wrong) right) audio-cpp-corrections-learned))
      (set-marker start nil)
      (set-marker finish nil))
    (message "Learned correction: %s -> %s" wrong right)
    (when audio-cpp-corrections-autosave
      (audio-cpp-save-corrections))))

;;;###autoload
(defun audio-cpp-save-corrections ()
  "Save learned corrections with Customize."
  (interactive)
  (customize-save-variable 'audio-cpp-corrections-learned
                           audio-cpp-corrections-learned)
  (message "Saved %d learned correction(s)"
           (length audio-cpp-corrections-learned)))

;;;; Spoken numbers

(defconst audio-cpp--number-words
  '(("zero" . 0) ("one" . 1) ("two" . 2) ("three" . 3) ("four" . 4)
    ("five" . 5) ("six" . 6) ("seven" . 7) ("eight" . 8) ("nine" . 9)
    ("ten" . 10) ("eleven" . 11) ("twelve" . 12) ("thirteen" . 13)
    ("fourteen" . 14) ("fifteen" . 15) ("sixteen" . 16)
    ("seventeen" . 17) ("eighteen" . 18) ("nineteen" . 19)
    ("twenty" . 20) ("thirty" . 30) ("forty" . 40) ("fifty" . 50)
    ("sixty" . 60) ("seventy" . 70) ("eighty" . 80) ("ninety" . 90)))

(defun audio-cpp--number-under-hundred (words)
  "Parse cardinal number WORDS below one hundred."
  (let ((first (cdr (assoc (car words) audio-cpp--number-words)))
        (second (cdr (assoc (cadr words) audio-cpp--number-words))))
    (cond
     ((and first (= (length words) 1)) first)
     ((and first (>= first 20) second (<= 1 second 9)
           (= (length words) 2))
      (+ first second))
     (t (user-error "Invalid number: %s" (string-join words " "))))))

(defun audio-cpp--number-under-thousand (words)
  "Parse cardinal number WORDS below one thousand."
  (if (equal (cadr words) "hundred")
      (let ((hundreds (if (equal (car words) "a") 1
                        (cdr (assoc (car words) audio-cpp--number-words))))
            (rest (cddr words)))
        (unless (and hundreds (<= 1 hundreds 9))
          (user-error "Invalid hundreds: %s" (string-join words " ")))
        (when (equal (car rest) "and")
          (setq rest (cdr rest))
          (unless rest (user-error "Missing number after and")))
        (+ (* hundreds 100)
           (if rest (audio-cpp--number-under-hundred rest) 0)))
    (audio-cpp--number-under-hundred words)))

(defun audio-cpp--number-integer (text)
  "Parse nonnegative integer TEXT, in digits or cardinal words."
  (if (string-match-p
       "\\`\\(?:[0-9]+\\|[0-9]\\{1,3\\}\\(?:,[0-9]\\{3\\}\\)+\\)\\'" text)
      (string-to-number (replace-regexp-in-string "," "" text))
    (let ((words (split-string text "[ \t-]+" t))
          (total 0) (limit 1000000000) group)
      (dolist (word words)
        (let ((scale (cdr (assoc word '(("million" . 1000000)
                                        ("thousand" . 1000))))))
          (if (not scale)
              (push word group)
            (unless (and group (< scale limit))
              (user-error "Invalid number scale: %s" text))
            (setq group (nreverse group))
            (when (and (> total 0) (equal (car group) "and"))
              (setq group (cdr group)))
            (let ((amount (if (equal group '("a")) 1
                            (audio-cpp--number-under-thousand group))))
              (unless (> amount 0)
                (user-error "Invalid number scale: %s" text))
              (setq total (+ total (* scale amount))
                    limit scale
                    group nil)))))
      (setq group (nreverse group))
      (when (and (> total 0) (equal (car group) "and"))
        (setq group (cdr group))
        (unless group (user-error "Missing number after and")))
      (cond
       (group (+ total (audio-cpp--number-under-thousand group)))
       ((> total 0) total)
       (t (user-error "No number given"))))))

(defun audio-cpp-parse-number (text &optional whole noerror)
  "Return the nonnegative number TEXT says, in digits or cardinal words.
Decimals may use a dot, or point/decimal followed by individual digits.
With WHOLE, reject decimals.  With NOERROR, return nil for invalid input."
  (save-match-data
    (let ((text (downcase (string-trim (or text "")))))
      (condition-case err
          (cond
           ((string-match "\\`\\([0-9,]*\\)\\.\\([0-9]+\\)\\'" text)
            (when whole (user-error "Not a whole number: %s" text))
            (let ((integer (match-string 1 text)) (fraction (match-string 2 text)))
              (string-to-number
               (format "%s.%s" (if (string-empty-p integer) 0
                                 (audio-cpp--number-integer integer))
                       fraction))))
           ((string-match "\\`\\(.*?\\)\\(?: \\|\\`\\)\\(?:point\\|decimal\\) \\(.+\\)\\'" text)
            (when whole (user-error "Not a whole number: %s" text))
            (let* ((integer (match-string 1 text))
                   (fraction (match-string 2 text))
                   (digits
                    (mapconcat
                     (lambda (word)
                       (if (string-match-p "\\`[0-9]+\\'" word) word
                         (let ((digit (cdr (assoc word audio-cpp--number-words))))
                           (unless (and digit (<= 0 digit 9))
                             (user-error "Invalid decimal digit: %s" word))
                           (number-to-string digit))))
                     (split-string fraction "[ \t-]+" t) "")))
              (string-to-number
               (format "%s.%s" (if (string-empty-p integer) 0
                                 (audio-cpp--number-integer integer))
                       digits))))
           (t (audio-cpp--number-integer text)))
        (user-error (if noerror nil (signal (car err) (cdr err))))))))

(defun audio-cpp--count (text)
  "Return the number TEXT says, or 1 when it is nil."
  (if (or (null text) (string-empty-p (string-trim text)))
      1
    (audio-cpp-parse-number text t)))

;;;; Ranges and targets

(defconst audio-cpp--unit-regexp "\\(word\\|sentence\\|paragraph\\|line\\)s?"
  "Regexp for a text unit, the singular in group 1.")

(defun audio-cpp--region ()
  "Return (BEG . END) of the active region, or nil."
  (and (use-region-p) (cons (region-beginning) (region-end))))

(defun audio-cpp--trim (beg end)
  "Return (BEG . END) without surrounding whitespace."
  (save-excursion
    (goto-char end)
    (skip-chars-backward " \t\n" beg)
    (setq end (point))
    (goto-char beg)
    (skip-chars-forward " \t\n" end)
    (cons (point) end)))

(defun audio-cpp--this-unit (unit)
  "Return (BEG . END) of the UNIT around point."
  (if (equal unit "line")
      (cons (line-beginning-position) (line-end-position))
    (let ((bounds (or (bounds-of-thing-at-point (intern unit))
                      (save-excursion
                        (skip-chars-backward " \t\n")
                        (and (not (bobp))
                             (progn (backward-char)
                                    (bounds-of-thing-at-point (intern unit))))))))
      (unless bounds (user-error "No %s at point" unit))
      (audio-cpp--trim (car bounds) (cdr bounds)))))

(defun audio-cpp--last-units (n unit)
  "Return (BEG . END) of the N UNITs before point."
  (if (equal unit "line")
      (cons (line-beginning-position (- 1 n)) (line-end-position 0))
    (save-excursion
      (if (equal unit "word")
          (while (and (not (bobp)) (not (eq (char-syntax (char-before)) ?w)))
            (backward-char))
        (skip-chars-backward " \t\n"))
      (when (equal unit "sentence")
        (goto-char (max (point) (save-excursion (backward-sentence)
                                                (forward-sentence) (point)))))
      (let ((end (point)))
        (pcase unit
          ("word" (backward-word n))
          ("sentence" (backward-sentence n))
          ("paragraph" (backward-paragraph n)
           (skip-chars-forward " \t\n")))
        (cons (point) end)))))

(defun audio-cpp--next-units (n unit)
  "Return (BEG . END) of the N UNITs after point."
  (if (equal unit "line")
      (cons (line-beginning-position 2) (line-end-position (1+ n)))
    (save-excursion
      (if (equal unit "word")
          (while (and (not (eobp)) (not (eq (char-syntax (char-after)) ?w)))
            (forward-char))
        (skip-chars-forward " \t\n"))
      (let ((beg (point)))
        (pcase unit
          ("word" (forward-word n))
          ("sentence" (forward-sentence n))
          ("paragraph" (forward-paragraph n) (skip-chars-backward " \t\n")))
        (cons beg (point))))))

(defun audio-cpp--that ()
  "Return (BEG . END) of the region or the last dictation in this buffer."
  (or (audio-cpp--region)
      (pcase-let ((`(,start . ,end) audio-cpp--last-dictation))
        (and start (markerp start) (marker-buffer start)
             (eq (marker-buffer start) (current-buffer))
             (audio-cpp--trim (marker-position start) (marker-position end))))
      (user-error "No region or dictation here")))

(defun audio-cpp--structural-range (spec)
  "Return (BEG END LINE-P) when SPEC names a part of the buffer, else nil."
  (let ((range
         (cond
          ((member spec '(nil "region" "the region" "selection" "the selection"))
           (cons (or (audio-cpp--region) (user-error "No region")) nil))
          ((member spec '("that" "this" "it")) (cons (audio-cpp--that) nil))
          ((string-match (concat "\\`\\(?:\\(?:this\\|the\\|current\\|the current\\) \\)?"
                                 audio-cpp--unit-regexp "\\'")
                         spec)
           (let ((unit (match-string 1 spec)))
             (cons (audio-cpp--this-unit unit) (equal unit "line"))))
          ((string-match (concat "\\`\\(?:the \\)?\\(last\\|previous\\|next\\)"
                                 "\\(?: \\(.+?\\)\\)? " audio-cpp--unit-regexp "\\'")
                         spec)
           (let* ((direction (match-string 1 spec))
                  (count (match-string 2 spec))
                  (unit (match-string 3 spec))
                  (n (audio-cpp--count count)))
             (cons (if (equal direction "next")
                       (audio-cpp--next-units n unit)
                     (audio-cpp--last-units n unit))
                   (equal unit "line"))))
          ((string-match-p
            (concat "\\`\\(?:\\(?:the \\)?\\(?:whole \\|entire \\)?"
                    "\\(?:buffer\\|file\\)\\|everything\\|all\\)\\'")
            spec)
           (cons (cons (point-min) (point-max)) nil)))))
    (when range
      (when (>= (caar range) (cdar range))
        (user-error "Nothing there: %s" spec))
      (list (caar range) (cdar range) (cdr range)))))

(defun audio-cpp--phrase-regexp (phrase)
  "Regexp matching the words of PHRASE with punctuation or space between."
  (mapconcat #'regexp-quote (split-string phrase)
             "[[:space:][:punct:]]+"))

(defun audio-cpp--letter-p (char)
  "Return non-nil when CHAR is a letter or digit."
  (and char (/= char ?_) (eq (char-syntax char) ?w)))

(defun audio-cpp--word-edge-p (pos before)
  "Return non-nil when no word continues past POS.
BEFORE is non-nil when checking the side before POS."
  (let ((char (if before (char-before pos) (char-after pos))))
    (cond ((null char) t)
          ((eq char ?_)
           (not (audio-cpp--letter-p (if before (char-before (1- pos))
                                       (char-after (1+ pos))))))
          (t (not (eq (char-syntax char) ?w))))))

(defun audio-cpp--whole-words-p (beg end)
  "Return non-nil when BEG to END is a whole-word match."
  (and (< beg end)
       (or (not (audio-cpp--letter-p (char-after beg)))
           (audio-cpp--word-edge-p beg t))
       (or (not (audio-cpp--letter-p (char-before end)))
           (audio-cpp--word-edge-p end nil))))

(defun audio-cpp--search (regexp bound &optional backward)
  "Search for REGEXP as whole words up to BOUND, forward or BACKWARD."
  (let (found)
    (while (and (not found)
                (if backward
                    (re-search-backward regexp bound t)
                  (re-search-forward regexp bound t)))
      (if (audio-cpp--whole-words-p (match-beginning 0) (match-end 0))
          (setq found (point))
        (goto-char (if backward (match-beginning 0) (1+ (match-beginning 0))))))
    found))

(defun audio-cpp--matches (regexp beg end)
  "Return the (BEG . END) of each match of REGEXP between BEG and END."
  (let ((case-fold-search t) matches)
    (save-excursion
      (goto-char beg)
      (while (audio-cpp--search regexp end)
        (push (cons (match-beginning 0) (match-end 0)) matches)))
    (nreverse matches)))

(defun audio-cpp--first-nearest (pred matches)
  "Return the first non-nil PRED of MATCHES, nearest point first."
  (let ((pt (point)))
    (or (cl-some pred (cl-remove-if-not (lambda (m) (<= (car m) pt (cdr m))) matches))
        (cl-some pred (reverse (cl-remove-if-not (lambda (m) (< (cdr m) pt)) matches)))
        (cl-some pred (cl-remove-if-not (lambda (m) (> (car m) pt)) matches)))))

(defun audio-cpp--nearest (regexp &optional beg end pred)
  "Return (BEG . END) of the match of REGEXP nearest point.
Look between BEG and END when given, otherwise in the window and then
the whole buffer."
  (let ((pred (or pred #'identity))
        (window (get-buffer-window (current-buffer))))
    (if beg
        (audio-cpp--first-nearest pred (audio-cpp--matches regexp beg end))
      (or (and window
               (audio-cpp--first-nearest
                pred (audio-cpp--matches regexp (window-start window)
                                         (window-end window t))))
          (audio-cpp--first-nearest
           pred (audio-cpp--matches regexp (point-min) (point-max)))))))

(defun audio-cpp--find (phrase)
  "Return (BEG . END) of PHRASE nearest point."
  (or (audio-cpp--nearest (audio-cpp--phrase-regexp phrase))
      (user-error "No \"%s\" here" phrase)))

(defun audio-cpp--splits (spec separator)
  "Return the ways of splitting SPEC in two at SEPARATOR."
  (let ((case-fold-search t) (start 0) splits)
    (while (string-match separator spec start)
      (push (cons (substring spec 0 (match-beginning 0))
                  (substring spec (match-end 0)))
            splits)
      (setq start (1+ (match-beginning 0))))
    (nreverse splits)))

(defun audio-cpp--through-range (spec &optional beg end)
  "Return (BEG . END) for SPEC as \"A through B\" or \"from A to B\".
Limit the search to BEG and END when given."
  (cl-some (pcase-lambda (`(,a . ,b))
             (let ((to (audio-cpp--phrase-regexp b)))
               (audio-cpp--nearest
                (audio-cpp--phrase-regexp a) beg end
                (lambda (from)
                  (save-excursion
                    (goto-char (cdr from))
                    (let ((case-fold-search t))
                      (and (audio-cpp--search to (or end (point-max)))
                           (cons (car from) (match-end 0)))))))))
           (append (audio-cpp--splits spec " \\(?:through\\|thru\\|until\\) ")
                   (and (string-prefix-p "from " spec)
                        (audio-cpp--splits (substring spec 5)
                                           " \\(?:to\\|through\\|thru\\|until\\) ")))))

(defun audio-cpp--scoped (spec)
  "Split SPEC as \"WORDS in TARGET\" into (WORDS BEG END), or nil."
  (cl-loop for (words . tail) in (audio-cpp--splits spec " in ")
           for range = (and (not (string-empty-p words))
                            (audio-cpp--structural-range tail))
           when range return (list words (nth 0 range) (nth 1 range))))

(defun audio-cpp-part-range (spec)
  "Return (BEG . END) of the part of the buffer SPEC names, or nil."
  (let ((range (audio-cpp--structural-range
                (and spec (downcase (string-trim spec))))))
    (and range (cons (car range) (cadr range)))))

(defun audio-cpp--target (spec)
  "Return (BEG . END) for the spoken target SPEC."
  (let ((spec (downcase (string-trim (or spec "")))))
    (if (string-empty-p spec)
        (or (audio-cpp--region) (user-error "No region"))
      (let ((range (audio-cpp--structural-range spec)))
        (cond
         (range (cons (nth 0 range) (nth 1 range)))
         ((audio-cpp--through-range spec))
         ((pcase-let ((`(,words ,beg ,end) (audio-cpp--scoped spec)))
            (and beg
                 (or (audio-cpp--nearest (audio-cpp--phrase-regexp words) beg end)
                     (user-error "No \"%s\" in that part" words)))))
         (t (audio-cpp--find spec)))))))

;;;; Editing verbs

(defun audio-cpp--tidy-gap (pos)
  "Remove one side of a double space at POS."
  (save-excursion
    (goto-char pos)
    (when (and (> pos (point-min)) (< pos (point-max))
               (memq (char-before) '(?\s ?\t))
               (memq (char-after) '(?\s ?\t)))
      (delete-char 1))))

(defun audio-cpp--title-case-region (beg end)
  "Title-case the words between BEG and END."
  (save-excursion
    (goto-char beg)
    (let ((first t))
      (while (re-search-forward "\\_<[[:alpha:]][[:alnum:]'-]*\\_>" end t)
        (let* ((word (match-string 0))
               (small (member (downcase word)
                              '("a" "an" "and" "as" "at" "but" "by" "for"
                                "in" "of" "on" "or" "the" "to" "with"))))
          (replace-match (if (and small (not first))
                             (downcase word)
                           (capitalize word))
                         t t))
        (setq first nil)))))

(defun audio-cpp-cmd-edit (verb target)
  "Apply VERB to the spoken TARGET."
  (undo-boundary)
  (let* ((range (audio-cpp--target target))
         (beg (car range))
         (end (cdr range)))
    (pcase verb
      ('select
       (goto-char beg)
       (set-mark end)
       (activate-mark)
       (message "Selected %d character(s)" (- end beg)))
      ('delete
       (delete-region beg end)
       (audio-cpp--tidy-gap (point))
       (deactivate-mark))
      ('cut
       (kill-region beg end)
       (audio-cpp--tidy-gap (point))
       (deactivate-mark))
      ('copy
       (kill-ring-save beg end)
       (deactivate-mark)
       (message "Copied"))
      ('capitalize
       (capitalize-region beg end)
       (deactivate-mark))
      ('upcase
       (upcase-region beg end)
       (deactivate-mark))
      ('downcase
       (downcase-region beg end)
       (deactivate-mark))
      ('title-case
       (audio-cpp--title-case-region beg end)
       (deactivate-mark)))
    (point)))

(defun audio-cpp-cmd-select (target)
  "Select the spoken TARGET."
  (audio-cpp-cmd-edit 'select target))

(defun audio-cpp-cmd-delete (target)
  "Delete the spoken TARGET."
  (audio-cpp-cmd-edit 'delete target))

(defun audio-cpp-cmd-cut (target)
  "Cut the spoken TARGET into the kill ring."
  (audio-cpp-cmd-edit 'cut target))

(defun audio-cpp-cmd-copy (target)
  "Copy the spoken TARGET to the kill ring."
  (audio-cpp-cmd-edit 'copy target))

(defun audio-cpp-cmd-capitalize (target)
  "Capitalize the spoken TARGET."
  (audio-cpp-cmd-edit 'capitalize target))

(defun audio-cpp-cmd-upcase (target)
  "Upcase the spoken TARGET."
  (audio-cpp-cmd-edit 'upcase target))

(defun audio-cpp-cmd-downcase (target)
  "Downcase the spoken TARGET."
  (audio-cpp-cmd-edit 'downcase target))

(defun audio-cpp-cmd-title-case (target)
  "Title-case the spoken TARGET."
  (audio-cpp-cmd-edit 'title-case target))

;;;; Formatting

(defun audio-cpp--markup (style)
  "Return (OPEN . CLOSE) for STYLE in the current major mode."
  (let ((org (derived-mode-p 'org-mode))
        (markdown (derived-mode-p 'markdown-mode)))
    (unless (or org markdown)
      (user-error "Formatting is only supported in Org and Markdown"))
    (pcase style
      ("bold" (if org '("*" . "*") '("**" . "**")))
      ((or "italic" "italics") (if org '("/" . "/") '("_" . "_")))
      ((or "underline" "underlined")
       (if org '("_" . "_") '("<u>" . "</u>")))
      ((or "code" "verbatim") (if org
                                   (if (string= style "code") '("~" . "~") '("=" . "="))
                                 '("`" . "`")))
      ((or "strike" "strikethrough" "strike through" "crossed out")
       (if org '("+" . "+") '("~~" . "~~")))
      (_ (user-error "Unknown format style: %s" style)))))

(defun audio-cpp--strip-formatting (beg end)
  "Remove markup entirely within BEG to END and return the new end.
Use Org's emphasis boundaries in Org buffers so identifiers such as
snake_case remain literal.  Text outside the target is never changed."
  (let ((limit (copy-marker end t)))
    (unwind-protect
        (save-excursion
          (if (derived-mode-p 'org-mode)
              (dolist (regexp (list org-emph-re org-verbatim-re))
                (goto-char (max (point-min) (1- beg)))
                (while (re-search-forward regexp (min (point-max) (1+ limit)) t)
                  (let ((start (match-beginning 2)) (finish (match-end 2)))
                    (when (and (>= start beg) (<= finish limit))
                      (delete-region (1- finish) finish)
                      (delete-region start (1+ start))
                      (goto-char (max (point-min) (1- start)))))))
            (dolist (style '("bold" "italic" "underline" "code" "strike"))
              (let* ((pair (audio-cpp--markup style))
                     (open (car pair)) (close (cdr pair))
                     (regexp (concat (regexp-quote open) "[^\n]+?"
                                     (regexp-quote close))))
                (goto-char beg)
                (while (re-search-forward regexp limit t)
                  (let ((start (match-beginning 0)) (finish (match-end 0)))
                    (unless (or (memq (char-syntax (or (char-before start) ?\s)) '(?w ?_))
                                (memq (char-syntax (or (char-after finish) ?\s)) '(?w ?_)))
                      (delete-region (- finish (length close)) finish)
                      (delete-region start (+ start (length open)))
                      (goto-char start)))))))
          (marker-position limit))
      (set-marker limit nil))))

(defun audio-cpp-cmd-format (style target)
  "Format the spoken TARGET with STYLE."
  (undo-boundary)
  (let* ((style (downcase (string-trim style)))
         (range (audio-cpp--target target))
         (beg (car range))
         (end (cdr range)))
    (if (member style '("plain" "normal" "none"))
        (progn
          (setq end (audio-cpp--strip-formatting beg end))
          (deactivate-mark)
          (goto-char end)
          (message "Removed formatting"))
      (let* ((pair (audio-cpp--markup style))
             (open (car pair))
             (close (cdr pair))
             (open-len (length open))
             (close-len (length close))
             (outer-beg (- beg open-len))
             (outer-end (+ end close-len))
             (outer-p (and (>= outer-beg (point-min))
                           (<= outer-end (point-max))
                           (string= (buffer-substring-no-properties
                                     outer-beg beg) open)
                           (string= (buffer-substring-no-properties
                                     end outer-end) close)))
             (inner-p (and (> (- end beg) (+ open-len close-len))
                           (string= (buffer-substring-no-properties
                                     beg (+ beg open-len)) open)
                           (string= (buffer-substring-no-properties
                                     (- end close-len) end) close))))
        (cond
         (outer-p
          (delete-region end outer-end)
          (delete-region outer-beg beg)
          (goto-char (- end open-len))
          (message "Removed formatting"))
         (inner-p
          (delete-region (- end close-len) end)
          (delete-region beg (+ beg open-len))
          (goto-char (- end open-len close-len))
          (message "Removed formatting"))
         (t
          (goto-char end)
          (insert close)
          (goto-char beg)
          (insert open)
          (goto-char (+ end open-len close-len))
          (message "Formatted %s" style)))
        (deactivate-mark)))))

;;;; Replacing

(defun audio-cpp--replace-in-range (a b beg end all)
  "Replace A with B between BEG and END.
When ALL is non-nil replace every occurrence, otherwise the nearest."
  (let ((regexp (audio-cpp--phrase-regexp a))
        (case-fold-search t)
        (limit (copy-marker end t))
        (count 0))
    (unwind-protect
        (save-excursion
          (goto-char beg)
          (while (and (audio-cpp--search regexp (marker-position limit))
                      (or all (zerop count)))
            (let* ((old (match-string-no-properties 0))
                   (new (audio-cpp--match-case old b)))
              (replace-match new t t))
            (cl-incf count)
            (unless all
              (goto-char (marker-position limit)))))
      (set-marker limit nil))
    count))

(defun audio-cpp--replace-splits (spec)
  "Return (A . B) splits of SPEC at \"with\", longest A first."
  (nreverse (audio-cpp--splits spec " with ")))

(defun audio-cpp-cmd-replace (spec)
  "Replace text described by SPEC, as \"A with B in TARGET\"."
  (undo-boundary)
  (let* ((spec (string-trim spec))
         (everywhere (string-match "\\`\\(.*\\) everywhere\\'" spec))
         (spec (if everywhere (string-trim (match-string 1 spec)) spec))
         (scope (when (string-match "\\`\\(.*\\) in \\(.+\\)\\'" spec)
                  (let* ((replacement (match-string 1 spec))
                         (target (match-string 2 spec))
                         (range (audio-cpp--structural-range (downcase target))))
                    (when range
                      (setq spec (string-trim replacement))
                      (cons (nth 0 range) (nth 1 range))))))
         (done nil))
    (dolist (pair (audio-cpp--replace-splits spec))
      (unless done
        (let* ((a (string-trim (car pair)))
               (b (string-trim (cdr pair)))
               (case-fold-search t))
          (cond
           ((and (member (downcase a) '("that" "this" "it"))
                 (audio-cpp--region))
            (let* ((range (audio-cpp--region))
                   (old (buffer-substring-no-properties
                         (car range) (cdr range))))
              (goto-char (cdr range))
              (delete-region (car range) (cdr range))
              (insert (audio-cpp--match-case old b))
              (setq done 1)
              (deactivate-mark)
              (message "Replaced %s with %s" a b)))
           (t
            (let ((range (cond
                          (everywhere (cons (point-min) (point-max)))
                          (scope scope)
                          (t (audio-cpp--nearest (audio-cpp--phrase-regexp a))))))
              (when (and range (not (string-empty-p a)))
                (let ((count (audio-cpp--replace-in-range
                              a b (car range) (cdr range)
                              (or everywhere (and scope t)))))
                  (when (> count 0)
                    (setq done count)
                    (deactivate-mark)
                    (message "Replaced %s with %s" a b))))))))))
    (unless done
      (user-error "Nothing to replace in %s" spec))))

;;;; Movement

(defun audio-cpp-cmd-go (where phrase)
  "Go WHERE (before or after) the nearest PHRASE."
  (let ((range (audio-cpp--target phrase)))
    (audio-cpp--remember-go-from)
    (goto-char (if (equal where "before") (car range) (cdr range)))
    (setq audio-cpp--last-word-target
          (list :regexp (audio-cpp--phrase-regexp phrase) :kind where))))

(defun audio-cpp-cmd-go-edge (edge unit)
  "Go to the EDGE (beginning or end) of the UNIT at point."
  (let ((range (audio-cpp--this-unit unit)))
    (audio-cpp--remember-go-from)
    (goto-char (if (member edge '("start" "beginning")) (car range) (cdr range)))))

(defun audio-cpp--remember-go-from ()
  "Remember point for a later spoken move, releasing the old marker."
  (when (markerp audio-cpp--go-from)
    (set-marker audio-cpp--go-from nil))
  (setq audio-cpp--go-from (point-marker)))

(defun audio-cpp-cmd-go-back ()
  "Go back to where point was before the last spoken move."
  (unless (and (markerp audio-cpp--go-from)
               (buffer-live-p (marker-buffer audio-cpp--go-from)))
    (user-error "No earlier spoken move"))
  (let ((here (point-marker))
        (destination audio-cpp--go-from))
    (switch-to-buffer (marker-buffer destination))
    (goto-char destination)
    (set-marker destination nil)
    (setq audio-cpp--go-from here)))

(defun audio-cpp-cmd-go-line (number)
  "Go to spoken line NUMBER."
  (goto-char (point-min))
  (forward-line (1- (audio-cpp-parse-number number t))))

(defun audio-cpp--flatten-imenu (index &optional prefix)
  "Return leaf entries from Imenu INDEX, qualified by optional PREFIX."
  (cl-mapcan
   (lambda (item)
     (when (and (consp item) (stringp (car item)))
       (let ((label (if prefix (concat prefix " / " (car item)) (car item))))
         (if (and (consp (cdr item)) (consp (cadr item)))
             (audio-cpp--flatten-imenu (cdr item) label)
           (list (cons label (cdr item)))))))
   index))

(defun audio-cpp-cmd-go-heading (name)
  "Go to the heading named NAME."
  (let ((case-fold-search t)
        (index (audio-cpp--flatten-imenu
                (save-excursion
                  (save-restriction
                    (widen)
                    (funcall imenu-create-index-function))))))
    (unless index (user-error "No headings in this buffer"))
    (let* ((choices (mapcar #'car (cl-remove-if-not #'consp index)))
           (choice (if (and name (not (string-empty-p name)))
                       (or (cl-find-if (lambda (c)
                                         (string-match-p
                                          (audio-cpp--phrase-regexp name)
                                          c))
                                       choices)
                           (user-error "No heading \"%s\"" name))
                     (completing-read "Heading: " choices nil t))))
      (imenu (assoc choice index)))))

(defun audio-cpp-cmd-next-match (direction)
  "Go to the next or previous match, according to DIRECTION."
  (unless audio-cpp--last-word-target
    (user-error "No earlier words to move to"))
  (let* ((regexp (plist-get audio-cpp--last-word-target :regexp))
         (backward (equal direction "previous")))
    (goto-char (if backward
                   (or (audio-cpp--search regexp (point-min) t)
                       (user-error "No previous match"))
                 (or (audio-cpp--search regexp (point-max))
                     (user-error "No next match"))))))

;;;; Structure: headings and lists

(defconst audio-cpp--structure-actions
  '((heading "new heading")
    (subheading "new subheading" "new sub heading" "new sub-heading")
    (item "new item" "new bullet" "new list" "start a list")
    (sub-item "new sub item" "new subitem" "new sub-item" "new sub bullet")
    (checkbox "new checkbox" "new check box"))
  "Structure actions and their spoken phrases.")

(defconst audio-cpp--structure-command-actions
  (append audio-cpp--structure-actions
          '((heading "next heading") (item "next item" "next bullet")))
  "Structure phrases available as commands.")

(defconst audio-cpp--md-item-regexp
  "^\\([ \t]*\\)\\(?:\\([-+*]\\)\\|\\([0-9]+\\)\\([.)]\\)\\)[ \t]+\\(\\[[ xX]\\][ \t]+\\)?"
  "A Markdown list item.")

(defun audio-cpp--structure-mode-p ()
  "Return non-nil when headings and lists can be made here."
  (derived-mode-p 'org-mode 'markdown-mode))

(defun audio-cpp--md-code-p (pos)
  "Return non-nil when POS is in a Markdown code block."
  (and (fboundp 'markdown-code-block-at-pos)
       (markdown-code-block-at-pos pos)))

(defun audio-cpp--md-heading-at ()
  "Return (POS . LEVEL) of the Markdown heading point is under."
  (save-excursion
    (end-of-line)
    (let (found)
      (while (and (not found) (re-search-backward "^\\(#+\\)[ \t]" nil t))
        (let ((level (length (match-string 1))))
          (unless (audio-cpp--md-code-p (point))
            (setq found (cons (point) level)))))
      found)))

(defun audio-cpp--md-section-end (from level)
  "Return where the section of a LEVEL heading at FROM ends."
  (save-excursion
    (goto-char from)
    (end-of-line)
    (let (end)
      (while (and (not end)
                  (re-search-forward (format "^#\\{1,%d\\}[ \t]" level) nil t))
        (unless (audio-cpp--md-code-p (match-beginning 0))
          (setq end (match-beginning 0))))
      (or end (point-max)))))

(defun audio-cpp--md-heading (deeper)
  "Make a Markdown heading, DEEPER levels below the current one."
  (let* ((at (audio-cpp--md-heading-at))
         (level (if at (min 6 (+ (cdr at) deeper)) 1)))
    (if at
        (goto-char (audio-cpp--md-section-end (car at) (cdr at)))
      (end-of-line))
    (skip-chars-backward " \t\n")
    (unless (bobp) (insert "\n\n"))
    (insert (make-string level ?#) " ")))

(defun audio-cpp--md-item-start ()
  "Return the start of the Markdown list item point is in, or nil."
  (save-excursion
    (beginning-of-line)
    (catch 'done
      (while t
        (cond ((looking-at-p audio-cpp--md-item-regexp) (throw 'done (point)))
              ((looking-at-p "[ \t]*$"))
              ((not (looking-at-p "[ \t]")) (throw 'done nil)))
        (when (bobp) (throw 'done nil))
        (forward-line -1)))))

(defun audio-cpp--md-item-end (start)
  "Return the end of the Markdown item at START."
  (save-excursion
    (goto-char start)
    (let ((indent (current-indentation))
          (end (line-end-position)))
      (while (and (zerop (forward-line 1)) (not (eobp))
                  (or (looking-at-p "[ \t]*$") (> (current-indentation) indent)))
        (unless (looking-at-p "[ \t]*$")
          (setq end (line-end-position))))
      end)))

(defun audio-cpp--start-list (checkbox)
  "Start a list on the next line, or here when empty.
With CHECKBOX, add an unchecked box."
  (end-of-line)
  (unless (string-blank-p (buffer-substring (line-beginning-position) (point)))
    (insert (if (and (derived-mode-p 'markdown-mode)
                     (not (save-excursion
                            (beginning-of-line)
                            (looking-at-p (concat audio-cpp--md-item-regexp
                                                  "\\|#+[ \t]")))))
                "\n\n" "\n")))
  (delete-horizontal-space)
  (insert "- " (if checkbox "[ ] " "")))

(defun audio-cpp--md-item (action)
  "Make the next Markdown item for ACTION."
  (let ((start (audio-cpp--md-item-start)))
    (if (not start)
        (audio-cpp--start-list (eq action 'checkbox))
      (goto-char start)
      (looking-at audio-cpp--md-item-regexp)
      (let ((indent (match-string 1))
            (bullet (match-string 2))
            (number (match-string 3))
            (delim (match-string 4))
            (checkbox (or (eq action 'checkbox) (match-beginning 5)))
            (content (- (or (match-beginning 5) (match-end 0))
                        (match-beginning 0))))
        (goto-char (audio-cpp--md-item-end start))
        (insert "\n"
                (if (eq action 'sub-item) (make-string content ?\s) indent)
                (cond ((and number (eq action 'sub-item)) (concat "1" delim))
                      (number (format "%d%s" (1+ (string-to-number number)) delim))
                      (t bullet))
                " "
                (if checkbox "[ ] " ""))))))

(defun audio-cpp-structure-do (action)
  "Do the structure ACTION here, leaving point where text goes."
  (barf-if-buffer-read-only)
  (unless (audio-cpp--structure-mode-p)
    (user-error "No headings or lists in %s" major-mode))
  (pcase action
    ('heading
     (if (derived-mode-p 'org-mode)
         (org-insert-heading-respect-content)
       (audio-cpp--md-heading 0)))
    ('subheading
     (if (derived-mode-p 'org-mode)
         (org-insert-subheading '(4))
       (audio-cpp--md-heading 1)))
    (_
     (if (not (derived-mode-p 'org-mode))
         (audio-cpp--md-item action)
       (let ((item (org-in-item-p)))
         (if (not item)
             (audio-cpp--start-list (eq action 'checkbox))
           (let ((checkbox (or (eq action 'checkbox)
                               (save-excursion
                                 (goto-char item)
                                 (org-at-item-checkbox-p)))))
             (org-insert-item checkbox)
             (when (eq action 'sub-item)
               (org-indent-item)))))))))

(defun audio-cpp--capitalize-first (text)
  "Return TEXT with its first letter capitalized."
  (if (string-empty-p text) text
    (concat (upcase (substring text 0 1)) (substring text 1))))

(defun audio-cpp-cmd-structure (phrase text)
  "Do the structure PHRASE with optional TEXT."
  (let ((action (car (cl-find-if (lambda (entry)
                                   (member (downcase phrase) (cdr entry)))
                                 audio-cpp--structure-command-actions))))
    (unless action (user-error "Unknown structure phrase: %s" phrase))
    (undo-boundary)
    (audio-cpp-structure-do action)
    (let ((text (string-trim (or text ""))))
      (when (not (string-empty-p text))
        (insert (audio-cpp--capitalize-first
                 (replace-regexp-in-string "[.!?]+\\'" "" text)))))))

(defun audio-cpp--structure-match (text)
  "Return (ACTION . REST) when TEXT starts with a structure phrase."
  (let* ((phrases (mapcan (lambda (entry) (copy-sequence (cdr entry)))
                          audio-cpp--structure-actions))
         (regexp (concat "\\`\\s-*\\(" (regexp-opt phrases) "\\)\\_>"
                         "[,.!?]*\\s-*\\(.*\\)\\'")))
    (when (string-match regexp text)
      (let* ((phrase (downcase (match-string 1 text)))
             (action (car (cl-find-if
                           (lambda (entry) (member phrase (cdr entry)))
                           audio-cpp--structure-actions))))
        (cons action (string-trim (match-string 2 text)))))))

(defun audio-cpp--sentences (text)
  "Split TEXT into sentences, keeping their punctuation."
  (let ((start 0) result)
    (while (string-match "\\([.!?]+\\)\\(?:[ \t\n]+\\|\\'\\)" text start)
      (push (substring text start (match-end 0)) result)
      (setq start (match-end 0)))
    (when (< start (length text))
      (push (substring text start) result))
    (nreverse result)))

;;;; Insertion of dictation

(defun audio-cpp--wake-regexp ()
  "Return the regexp matching `audio-cpp-wake-words'."
  (concat (regexp-opt audio-cpp-wake-words 'words) "[,.!?]*"))

(defun audio-cpp--strip-wake (text)
  "Return TEXT without a leading wake word, or nil."
  (when audio-cpp-wake-words
    (let ((case-fold-search t))
      (when (string-match (concat "\\`\\s-*" (audio-cpp--wake-regexp) "\\s-*")
                          text)
        (substring text (match-end 0))))))

(defun audio-cpp--find-commands (text)
  "Return the command chain for TEXT, or nil."
  (let* ((text (audio-cpp--command-text text))
         (corrected (audio-cpp-apply-corrections text t)))
    (or (audio-cpp--chain-commands text)
        (and (not (equal text corrected))
             (audio-cpp--chain-commands corrected)))))

(defun audio-cpp--chain-commands (text)
  "Return parsed chain for TEXT, or nil."
  (let ((parts (audio-cpp--chain-parts text)))
    (if (> (length parts) 1)
        (let ((commands (mapcar #'audio-cpp-find-command parts)))
          (and (cl-every #'identity commands)
               (cl-mapcar #'cons parts commands)))
      (let ((command (audio-cpp-find-command text)))
        (and command (list (cons text command)))))))

(defun audio-cpp--split-wake (text)
  "Split TEXT into (KIND . STRING) pieces around wake words.
KIND is `text' or `command'."
  (if (not (and audio-cpp-wake-word-commands audio-cpp-wake-words))
      (list (cons 'text text))
    (let ((case-fold-search t)
          (regexp (audio-cpp--wake-regexp))
          (pos 0)
          pieces)
      (while (and (< pos (length text)) (string-match regexp text pos))
        ;; Command parsing performs regexp searches of its own.
        (let* ((wake-start (match-beginning 0))
               (wake-end (match-end 0))
               (wake (substring text wake-start wake-end))
               (before (substring text pos wake-start))
               (after (substring text wake-end)))
          (when (not (string-empty-p before))
            (push (cons 'text before) pieces))
          (if (audio-cpp--find-commands after)
              (progn
                (push (cons 'command after) pieces)
                (setq pos (length text)))
            (push (cons 'text wake) pieces)
            (setq pos (max (1+ pos) wake-end)))))
      (when (< pos (length text))
        (push (cons 'text (substring text pos)) pieces))
      (nreverse pieces))))

(defun audio-cpp--insert-structured (text)
  "Insert TEXT, turning sentence-initial structure phrases into headings/items."
  (let* ((sentences (audio-cpp--sentences text))
         (structured (cl-some (lambda (sentence)
                                (audio-cpp--structure-match (string-trim sentence)))
                              sentences)))
    (if (not structured)
        (insert text)
      (let ((pending nil)
            (heading-body nil))
        (dolist (sentence sentences)
          (let* ((trimmed (string-trim sentence))
                 (match (and (not (string-empty-p trimmed))
                             (audio-cpp--structure-match trimmed))))
            (cond
             (match
              (when pending
                (audio-cpp-structure-do pending)
                (setq pending nil))
              (let ((action (car match))
                    (rest (replace-regexp-in-string "[.!?]+\\'" "" (cdr match))))
                (if (string-empty-p rest)
                    (setq pending action)
                  (audio-cpp-structure-do action)
                  (insert (audio-cpp--capitalize-first rest))
                  (setq heading-body
                        (memq action '(heading subheading))))))
             (pending
              (audio-cpp-structure-do pending)
              (insert (audio-cpp--capitalize-first
                       (replace-regexp-in-string "[.!?]+\\'" "" trimmed)))
              (setq heading-body (memq pending '(heading subheading)))
              (setq pending nil))
             (t
              (when (and heading-body (not (bolp)))
                (insert "\n"))
              (insert sentence)
              (setq heading-body nil)))))
        (when pending
          (audio-cpp-structure-do pending))))))

(defun audio-cpp--set-last-dictation (range)
  "Remember dictated RANGE, releasing the markers of its predecessor."
  (unless (eq range audio-cpp--last-dictation)
    (when (consp audio-cpp--last-dictation)
      (dolist (marker (list (car audio-cpp--last-dictation)
                           (cdr audio-cpp--last-dictation)))
        (when (markerp marker) (set-marker marker nil))))
    (setq audio-cpp--last-dictation range)))

(defun audio-cpp-insert-dictation (text)
  "Insert TEXT as dictation at point.
Apply corrections, run commands introduced by wake words, and handle
spoken headings and list items.  Return the end position."
  (let ((range nil))
    (setq text (audio-cpp-apply-corrections text))
    (dolist (piece (audio-cpp--split-wake text))
      (if (eq (car piece) 'command)
          (progn
            (audio-cpp-run-command-text (cdr piece))
            ;; A command may move point or switch buffers.  Subsequent text
            ;; must never extend a range across pre-existing buffer contents.
            (setq range nil))
        (let* ((buffer (current-buffer))
               (after-change-functions
                (cons
                 (lambda (beg end old-length)
                   (when (and (eq (current-buffer) buffer)
                              (zerop old-length) (< beg end))
                     (if (and range
                              (eq (marker-buffer (car range)) buffer)
                              (<= beg (marker-position (cdr range)))
                              (>= end (marker-position (car range))))
                         (progn
                           (set-marker (car range) (min beg (car range)))
                           (set-marker (cdr range) (max end (cdr range))))
                       (setq range (cons (copy-marker beg t) (copy-marker end))))
                     (audio-cpp--set-last-dictation range)))
                 after-change-functions)))
          (unless (string-empty-p (cdr piece))
            (audio-cpp--insert-structured (cdr piece))))))
    (point)))

;;;; Commands

(defvar audio-cpp-commands nil
  "Built-in voice commands, defined below.")

(defun audio-cpp--command-text (text)
  "Normalize TEXT for command matching."
  (string-trim
   (replace-regexp-in-string
    "[ \t\n]+" " "
    (replace-regexp-in-string
     "[,;:]\\|[.?!]+\\(?:[ \t\n]\\|\\'\\)" " " text))))

(defun audio-cpp--strip-cancel (text)
  "Return (BEFORE . CANCEL) when TEXT ends with a cancel word."
  (when audio-cpp-cancel-words
    (let ((case-fold-search t)
          (regexp (concat "\\(?:\\`\\|[,;:.!? \t\n]+\\)\\("
                          (mapconcat (lambda (word)
                                       (replace-regexp-in-string
                                        " +" "[ \t\n]+" (regexp-quote word)))
                                     audio-cpp-cancel-words "\\|")
                          "\\)\\b[,;:.!?]*[ \t\n]*\\'")))
      (when (string-match regexp text)
        (cons (substring text 0 (match-beginning 0))
              (match-string 1 text))))))

(defun audio-cpp--chain-parts (text)
  "Split TEXT at `audio-cpp-chain-words'."
  (if (not audio-cpp-chain-words)
      (list text)
    (let ((regexp (concat "[ \t\n]+"
                          (regexp-opt audio-cpp-chain-words 'words)
                          "[ \t\n]+"))
          (start 0) parts)
      (while (string-match regexp text start)
        (push (substring text start (match-beginning 0)) parts)
        (setq start (match-end 0)))
      (push (substring text start) parts)
      (nreverse parts))))

(defun audio-cpp-find-command (text)
  "Return (FUNCTION . ARGS) for command TEXT, or nil."
  (let ((case-fold-search t)
        (text (audio-cpp--command-text text)))
    (cl-loop for (pattern function _help) in
             (append audio-cpp-extra-commands audio-cpp-commands)
             when (string-match (concat "\\`\\(?:" pattern "\\)\\'") text)
             return (cons function
                          (cl-loop for group from 1 to (regexp-opt-depth pattern)
                                   collect (match-string group text))))))

(defun audio-cpp--execute-command (command raw)
  "Execute COMMAND, a (FUNCTION . ARGS), with RAW text available."
  (let ((audio-cpp-raw-command raw))
    (cond
     ((cdr command) (apply (car command) (cdr command)))
     ((commandp (car command)) (call-interactively (car command)))
     (t (funcall (car command)))))
  (when audio-cpp-log-commands
    (message "audio-cpp command: %s" raw)))

(defun audio-cpp-run-command-text (text)
  "Run TEXT as one or more voice commands.
Return non-nil when TEXT was a command (including a cancellation), nil
when no command matched."
  (let* ((raw (string-trim (or text "")))
         (raw (or (audio-cpp--strip-wake raw) raw))
         (cancel (audio-cpp--strip-cancel raw))
         (raw (if cancel (string-trim (car cancel)) raw))
         (normalized (audio-cpp--command-text raw))
         (chain (and (not cancel)
                     (not (string-empty-p normalized))
                     (audio-cpp--find-commands raw))))
    (cond
     (cancel
      (message "Cancelled: %s" (cdr cancel))
      t)
     (chain
      (dolist (entry chain)
        (audio-cpp--execute-command (cdr entry) (car entry)))
      t)
     (t nil))))

;;;###autoload
(defun audio-cpp-what-can-i-say ()
  "Display the available voice commands."
  (interactive)
  (let ((buffer (get-buffer-create "*audio-cpp commands*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "audio-cpp voice commands\n\n")
        (dolist (entry (append audio-cpp-extra-commands audio-cpp-commands))
          (insert (format "%-50s %s\n"
                          (or (nth 2 entry) (car entry))
                          (if (memq entry audio-cpp-extra-commands)
                              "(custom)" ""))))
        (insert "\nA command must match the whole phrase, ignoring case and punctuation.\n"
                "Dictation commands start with "
                (string-join audio-cpp-wake-words " or ")
                ".\n"))
      (goto-char (point-min))
      (special-mode))
    (display-buffer buffer)))

;;;; Built-in command table

(defvar audio-cpp-cmd-structure)

(defconst audio-cpp-commands
  `(("select\\(?: \\(.+\\)\\)?" audio-cpp-cmd-select "select TARGET")
    ("delete\\(?: \\(.+\\)\\)?" audio-cpp-cmd-delete "delete TARGET")
    ("cut\\(?: \\(.+\\)\\)?" audio-cpp-cmd-cut "cut TARGET")
    ("\\(?:copy\\|yank\\)\\(?: \\(.+\\)\\)?"
     audio-cpp-cmd-copy "copy TARGET")
    ("\\(?:capitalize\\|cap\\)\\(?: \\(.+\\)\\)?"
     audio-cpp-cmd-capitalize "capitalize TARGET")
    ("\\(?:uppercase\\|upper case\\|upcase\\|all caps\\)\\(?: \\(.+\\)\\)?"
     audio-cpp-cmd-upcase "uppercase TARGET")
    ("\\(?:lowercase\\|lower case\\|downcase\\)\\(?: \\(.+\\)\\)?"
     audio-cpp-cmd-downcase "lowercase TARGET")
    ("title case\\(?: \\(.+\\)\\)?" audio-cpp-cmd-title-case "title case TARGET")
    (,(concat "format \\("
              (regexp-opt '("bold" "italic" "italics" "underline" "underlined"
                            "code" "verbatim" "strike through" "strikethrough"
                            "strike" "crossed out" "plain" "normal" "none"))
              "\\)\\(?: \\(.+\\)\\)?")
     audio-cpp-cmd-format
     "format bold|italic|underline|code|verbatim|strike through|plain TARGET")
    ("replace \\(.+\\)" audio-cpp-cmd-replace
     "replace A with B [in TARGET | everywhere]")
    ("go \\(before\\|after\\) \\(.+\\)" audio-cpp-cmd-go "go before|after WORDS")
    ("go to \\(?:the \\)?\\(start\\|beginning\\|end\\) of \\(?:the \\|this \\)?\\(.+?\\)"
     audio-cpp-cmd-go-edge "go to start|end of UNIT")
    ("go to \\(?:the \\)?line \\(.+\\)" audio-cpp-cmd-go-line "go to line N")
    ("go to \\(?:the \\)?heading\\(?: \\(.+\\)\\)?" audio-cpp-cmd-go-heading
     "go to heading [NAME]")
    ("go to \\(?:the \\)?top" beginning-of-buffer "go to top")
    ("go to \\(?:the \\)?bottom" end-of-buffer "go to bottom")
    ("go back" audio-cpp-cmd-go-back "go back")
    ("\\(next\\|previous\\) one" audio-cpp-cmd-next-match "next|previous one")
    ("join \\(?:the \\)?last\\(?: \\(.+?\\)\\)? sentences?\\( with \\(?:a \\)?comma\\)?"
     audio-cpp-cmd-join "join last [N] sentence(s) [with comma]")
    (,(concat "\\(" (regexp-opt (mapcan (lambda (entry)
                                          (copy-sequence (cdr entry)))
                                        audio-cpp--structure-command-actions))
                              "\\)\\(?: \\(.+\\)\\)?")
     audio-cpp-cmd-structure
     "new heading|subheading|item|sub item|checkbox [TEXT]")
    ("save\\(?: \\(?:the \\)?\\(?:file\\|buffer\\)\\)?" save-buffer "save")
    ("undo\\(?: that\\)?" undo "undo")
    ("redo" audio-cpp-cmd-redo "redo")
    ("scratch that" audio-cpp-cmd-scratch "scratch that")
    ("paste\\(?: that\\| it\\)?" yank "paste")
    ("new line" newline "new line")
    ("new paragraph" audio-cpp-cmd-new-paragraph "new paragraph")
    ("comment \\(?:that\\|this\\|line\\)" comment-line "comment that")
    ("close\\(?: \\(?:the \\|this \\)?buffer\\)?" kill-current-buffer "close buffer")
    ("scroll \\(down\\|up\\)" audio-cpp-cmd-scroll "scroll down|up")
    ("other window" other-window "other window")
    ("search\\(?: for\\)?\\(?: \\(.+\\)\\)?" audio-cpp-cmd-search "search [TEXT]")
    ("switch\\(?: to\\)?\\(?: buffer\\)?\\(?: \\(.+\\)\\)?"
     audio-cpp-cmd-switch-buffer "switch to [buffer] NAME")
    ("run command \\(.+\\)" audio-cpp-cmd-run-command "run command NAME")
    ("what can i say" audio-cpp-what-can-i-say "what can I say")
    ("schedule\\(?: it\\| this\\)?\\(?: for\\)? \\(.+\\)"
     audio-cpp-cmd-schedule "schedule [for] today|tomorrow|next week|on DAY")
    ("mark \\(?:it \\|this \\)?\\(?:done\\|dunn\\)" audio-cpp-cmd-mark-done
     "mark done")
    ("toggle \\(?:todo\\|toto\\)" audio-cpp-cmd-toggle-todo "toggle todo")
    ("open \\(?:the \\)?agenda" org-agenda "open agenda"))
  "Built-in voice commands as (PATTERN FUNCTION HELP).")

;;;; Miscellaneous command implementations

(defun audio-cpp-cmd-redo ()
  "Redo the last undone change."
  (if (fboundp 'undo-redo) (undo-redo) (undo)))

(defun audio-cpp-cmd-scratch ()
  "Delete the last dictation."
  (pcase-let ((`(,start . ,end) audio-cpp--last-dictation))
    (unless (and (markerp start) (markerp end)
                 (eq (marker-buffer start) (current-buffer))
                 (eq (marker-buffer end) (current-buffer)))
      (user-error "No dictation to scratch"))
    (let ((beg (marker-position start))
          (end (marker-position end)))
      (when (and beg end (> end beg))
        (kill-region beg end)
        (audio-cpp--tidy-gap beg)
        (audio-cpp--set-last-dictation nil)))))

(defun audio-cpp-cmd-new-paragraph ()
  "Insert a paragraph break."
  (insert "\n\n"))

(defun audio-cpp-cmd-scroll (direction)
  "Scroll according to DIRECTION."
  (if (equal direction "down") (scroll-up-command) (scroll-down-command)))

(defun audio-cpp-cmd-search (text)
  "Search for TEXT, or prompt when it is nil."
  (if (fboundp 'consult-line)
      (consult-line text)
    (let ((isearch-forward t))
      (isearch-mode t nil nil nil)
      (when (and text (not (string-empty-p text)))
        (isearch-yank-string text)
        (isearch-search-and-update)))))

(defun audio-cpp-cmd-switch-buffer (name)
  "Switch to buffer NAME, or prompt for one."
  (cond
   ((and name (not (string-empty-p name))) (switch-to-buffer name))
   ((fboundp 'consult-buffer) (funcall #'consult-buffer))
   (t (switch-to-buffer
       (completing-read "Buffer: " (mapcar #'buffer-name (buffer-list))
                        nil t)))))

(defun audio-cpp-cmd-run-command (name)
  "Run the Emacs command named NAME."
  (let* ((resolved (intern-soft
                    (replace-regexp-in-string " " "-" (downcase name))))
         (prompted (not (commandp resolved)))
         (command (if prompted
                      (intern-soft
                       (completing-read "Command: " obarray #'commandp t))
                    resolved)))
    (when (and (commandp command)
               (or prompted
                   (memq command audio-cpp-safe-commands)
                   (not audio-cpp-confirm-run-command)
                   (y-or-n-p (format "Run voice command `%s'? " command))))
      (call-interactively command))))

(defun audio-cpp-cmd-join (count comma)
  "Join the last COUNT sentences, with COMMA when non-nil.
Nil COUNT joins two sentences.  Joining N sentences removes N-1 boundaries."
  (undo-boundary)
  (let ((n (if count (audio-cpp--count count) 2))
        (sentence-end-double-space nil))
    (unless (> n 0) (user-error "Sentence count must be positive"))
    (save-excursion
      (skip-chars-backward " \t\n")
      (let ((end (copy-marker (point))))
        (unwind-protect
            (progn
              (backward-sentence n)
              (dotimes (_ (1- n))
                (when (re-search-forward "[.!?]+[\"']?[ \t\n]+" end t)
                  (replace-match (if comma ", " " ") t))))
          (set-marker end nil))))))

(defun audio-cpp-cmd-schedule (when)
  "Schedule the Org entry at point for WHEN."
  (require 'org)
  (let* ((when (string-remove-prefix "on " (downcase when)))
         (date (format-time-string
                "%Y-%m-%d"
                (org-read-date nil t (pcase when
                                       ("today" ".")
                                       ("tomorrow" "+1d")
                                       ("next week" "+1w")
                                       ("next month" "+1m")
                                       (_ when))))))
    (if (derived-mode-p 'org-agenda-mode)
        (org-agenda-schedule nil date)
      (org-schedule nil date))))

(defun audio-cpp-cmd-mark-done ()
  "Mark the Org entry at point as done."
  (require 'org)
  (if (derived-mode-p 'org-agenda-mode)
      (org-agenda-todo 'done)
    (org-todo 'done)))

(defun audio-cpp-cmd-toggle-todo ()
  "Cycle the TODO state of the Org entry at point."
  (require 'org)
  (call-interactively (if (derived-mode-p 'org-agenda-mode)
                          #'org-agenda-todo #'org-todo)))

;;;; Helpers for custom commands

(defun audio-cpp-with-input (text function)
  "Call FUNCTION with TEXT inserted at its first prompt."
  (let ((minibuffer-setup-hook
         (cons (lambda () (insert text)) minibuffer-setup-hook)))
    (call-interactively function)))

(defun audio-cpp-downcase-first-word (text)
  "Lowercase the first word of TEXT."
  (if (string-empty-p text) text
    (replace-regexp-in-string "\\`\\([[:alpha:]]+\\)"
                              (lambda (word) (downcase word)) text t t)))

(provide 'audio-cpp-commands)
;;; audio-cpp-commands.el ends here
