EMACS ?= emacs

.PHONY: all compile test clean

all: compile test

compile:
	$(EMACS) -Q --batch -L . \
	  --eval '(progn (byte-compile-file "audio-cpp-languages.el") (byte-compile-file "audio-cpp-commands.el") (byte-compile-file "audio-cpp-hold.el") (byte-compile-file "audio-cpp.el"))'
	$(EMACS) -Q --batch -L . -L test \
	  --eval '(byte-compile-file "test/audio-cpp-test.el")'

test:
	$(EMACS) -Q --batch -L . -L test \
	  -l test/audio-cpp-test.el -f ert-run-tests-batch-and-exit

clean:
	rm -f *.elc test/*.elc
