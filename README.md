# Blueprint

A syntactic code map for Swift: declarations, references and calls, resolved without a compiler. Every edge records how it was resolved, so a tool can tell a certain answer from a guess.

| Basis | Meaning |
|---|---|
| `lexical` | one declaration fits through the scope chain and imports |
| `qualified` | a spelled receiver type: `Type.member`, `self.member`, `crate.top` with `crate: Crate`, `Shelf().place` |
| `labels` | overloads told apart by argument labels |
| `dispatch` | a call to a protocol requirement; the conformer is decided at run time |
| `candidates` | more than one declaration remains |
| `unresolved(reason)` | not resolved (`$0`, an implicit member, an unknown receiver type); same-named declarations are listed for review |

## How it works

- **Scanner:** bytes to tokens. Comments are dropped; strings become literal segments with interpolated code scanned in between (multiline, raw `#"…"#`, nested block comments).
- **Extractor:** one pass with a stack of typed scopes. Declarations are found at statement heads from the profile's introducer table (after attributes and modifiers); every other name becomes an occurrence with its shape, receiver and call labels. No grammar.
- **Linker:** symbols get keys (`swift:Module/Type.member(label:Type)`), occurrences resolve through scopes, extensions, conformances, imports, spelled types, aliases and generic constraints.
- **Queries:** `find`, `outline`, `expand` (paged, with a frontier).

## CLI

```
blueprint find Shelving.place
blueprint outline Sources/Shelf/shelf.swift
blueprint expand "Shelf.place(_:at:)" --depth 2
blueprint stats
```

Add `--json` for the same values the Agentic tools return; `--root` picks the package.

## Layout

| Target | Holds |
|---|---|
| `Blueprint` | profiles, scanner, extractor, linker, index, queries |
| `BlueprintText` | text renderings shared by the CLI and Agentic tools |
| `BlueprintCLI` | the `blueprint` binary |

Tests: `Tests/` (`t_blueprint`, TestFlows), fixtures built in memory.
