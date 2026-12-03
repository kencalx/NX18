# NBAssembler's instruction encoder (test-only)

`nbas/grammar.py` from [QianyanTech/NBAssembler](https://github.com/QianyanTech/NBAssembler) by Alvin Zhu, MIT (`LICENSE` beside this file), upstream commit `b9a4e95f02c019d046dbd28a88effed74b57cc15`, unmodified. Only this file is taken: the rest of NBAssembler (cubin, ELF and PTX handling, and the `nvdisasm` caller in `tool.py`) is not needed.

It encodes NVIDIA SASS text into instruction words for Maxwell and Pascal (`grammar_61`, used for SM53, the Switch) and Turing and Ampere (`grammar_75`, used for SM86, the Switch 2). NX 18 uses it in tests only, through `dm/gfx/tests/sass.py`, so translator tests can be written as assembly instead of hand-copied hex. It never runs in a build or an app.

Its preprocessing helpers (`process_include`, `process_python_code`) can execute Python embedded in an assembly file; `sass.py` does not call them and only encodes single lines written in the tests.

Graphics-stage input and output instructions (IPA, ALD/AST, OUT, PIXLD, ISBERD, AL2P, KIL) are not in its grammar: tests of those stay hand-encoded.
