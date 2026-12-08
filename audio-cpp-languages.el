;;; audio-cpp-languages.el --- Language codes for audio-cpp.el -*- lexical-binding: t; -*-

;; Copyright (C) 2022 Imran Khan.
;; Copyright (C) 2026 audio-cpp.el contributors.

;; Author: Imran Khan <imran@khan.ovh>
;; Maintainer: Chetan Koneru <hadoopchetan@gmail.com>
;; Assisted-by: Gemini:gemini-4-argon
;; Assisted-by: Codex:GPT-6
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
;; Completion table used by `audio-cpp-select-language'.  The codes here
;; follow the Whisper convention and are understood by most ASR models
;; served by audio.cpp.  Some models use regional tags instead (Nemotron,
;; for example, expects values such as "en-US"); `audio-cpp-language' is a
;; plain string, so any value the model documents can be used.

;;; Code:

(defvar audio-cpp--languages
  '(("Auto-Detect" . "auto")
    ("English" . "en")
    ("Chinese" . "zh")
    ("German" . "de")
    ("Spanish" . "es")
    ("Russian" . "ru")
    ("Korean" . "ko")
    ("French" . "fr")
    ("Japanese" . "ja")
    ("Portuguese" . "pt")
    ("Turkish" . "tr")
    ("Polish" . "pl")
    ("Catalan" . "ca")
    ("Dutch" . "nl")
    ("Arabic" . "ar")
    ("Swedish" . "sv")
    ("Italian" . "it")
    ("Indonesian" . "id")
    ("Hindi" . "hi")
    ("Finnish" . "fi")
    ("Vietnamese" . "vi")
    ("Hebrew" . "he")
    ("Ukrainian" . "uk")
    ("Greek" . "el")
    ("Malay" . "ms")
    ("Czech" . "cs")
    ("Romanian" . "ro")
    ("Javanese" . "jw")
    ("Sundanese" . "su")
    ("Cantonese" . "yue")
    ("English (US)" . "en-US")
    ("English (GB)" . "en-GB")
    ("Spanish (Spain)" . "es-ES")
    ("French (France)" . "fr-FR")
    ("German (Germany)" . "de-DE")
    ("Italian (Italy)" . "it-IT")
    ("Portuguese (Brazil)" . "pt-BR")
    ("Chinese (Mandarin)" . "zh-CN"))
  "Alist of language names and codes for audio.cpp ASR models.

This table is only a completion convenience.  The code is sent verbatim as
the `language' multipart field, so regional and model-specific values are
allowed too.  The original Whisper codes come from
https://github.com/ggerganov/whisper.cpp")

(provide 'audio-cpp-languages)
;;; audio-cpp-languages.el ends here
