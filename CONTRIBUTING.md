# Contributing

## Requirements

- macOS 27 or later, Xcode 27+ command line tools (Swift 6.4+); macOS 26 with
  Xcode 26.2+ (Swift 6.2+) is supported experimentally on the Metal GPU backend.
- For the real-model tests and the benches: the fine-tuned Gemma 4 E2B Core AI model at
  `models/gemma-4-E2B-skyfall_coreai_4k.litertlm` and the runtime dylibs from
  `scripts/fetch_runtime.sh` (both gitignored).
- Accessibility permission for your terminal, for live tree walks.

## Build and test

```sh
cd swift
swift build -c release     # warning-free is the bar
swift test                 # core, session, voice, onboarding suites
SKYFALL_REAL_MODEL=1 swift test   # + the three real-model tests
```

## Conventions

- Swift 6 strict concurrency; the engine lives on one dedicated thread owned
  by a run loop, addressed through channels (the LiteRT handles are not
  `Send`).
- Prompt templates, the id alphabet and the softmax live in one place
  (`SkyfallCore/Model.swift`) — every stage that reaches the model shares
  them.
- Bench numbers are real clocks, preview only; nothing is simulated or
  injected. `bench tasks` is the exception: the model and the live loop are
  real, the apps are simulated, so it counts finished tasks and is not a
  latency number. Tune on its `dev` tasks, only report the `test`,
  `heldout` and `fresh` ones. A benchmark result commits as JSON under `bench/results/` and is
  rendered by `scripts/bench_compare.py`.
- Model processes: run them one at a time under `scripts/memguard.sh`
  (tree-aware peak RSS limit) when measuring or verifying.
- Committed files are linted by `scripts/lint_names.sh`: competitor/legacy
  product names (patterns from `config/denylist.local`, gitignored, or the
  `NAME_DENYLIST` CI secret) and scrub patterns (personal absolute paths,
  emails) committed in the script itself.

## Adding a language

The words that depend on a language are data in `SkyfallCore/Languages/`, one file per
language. Copy `Korean.swift` (endings attached to words), `English.swift` (words
stand apart) or `Spanish.swift` (words stand apart, verbs change their ending),
translate it and add it to `Language.all`. `LanguageTests` then checks that
nothing is missing; add the language's own risky and ordinary labels next to
`KoreanSafetyTests`. `apps` holds how to ask for an app: verbs that come last,
and nicknames; macOS itself says what its apps are called. `commands` holds
commands with the verb first, each under the English it stands for: "abre Notas"
is read as "open Notas". The rest of the rules (`Grammar.swift`, `NextStep.swift`,
…) still knows English only.

## Layout

See the repository layout in the README. The short version: `SkyfallCore` is
the cascade and the model boundary, `SkyfallLiteRT` the dlopen bindings,
`SkyfallVoice` the speech stack, `SkyfallSession` the event contract between
drivers and UI, `SkyfallL10n` the shared UI string tables and language
negotiation, `SkyfallOnboarding` the download and first-run flow,
`SkyfallApp` the menu-bar app, `skyfall` the CLI.

## Adding a UI localization

No Swift code or build-script changes are required to add another UI language:

1. Copy `swift/Sources/SkyfallL10n/Resources/en.lproj/` to `<lang>.lproj/`
   (using a BCP-47 identifier such as `ja`, `ko`, `zh-Hant`, `fr`) and
   translate the five `.strings` tables (`Common`, `App`, `Settings`,
   `Onboarding`, `Session`).
2. Copy `config/Localization/en.lproj/InfoPlist.strings` to
   `config/Localization/<lang>.lproj/InfoPlist.strings` and translate the
   usage descriptions.
3. Run `swift test --no-parallel --filter "SkyfallAppTests|SkyfallOnboardingTests"`.
   `LocalizationTests` automatically discovers every bundled `.lproj`, checks
   key parity, duplicate keys, empty values, format specifiers, and verifies
   all 9 Settings toolbar tabs fit within the window width.
   `scripts/build_app.sh` automatically populates `CFBundleLocalizations` from
   the shipped `.lproj` folders, and Settings › General picks up the new
   language automatically.

## Releasing

docs/RELEASING.md, step by step. The first commit and the tags live on
GitHub; CI (`.github/workflows/`) builds, tests and lints every push and
runs the release chain on `v*` tags when the signing secrets exist.