# Contributing to RoomCheck

Thanks for taking a look. RoomCheck is small: a Swift package in `Sources/RoomCheck` and `Tests/RoomCheckTests`, and a TypeScript port in `web/`.

## Ground rules

- Keep the algorithms and their constants in step between Swift and TypeScript. The two versions must agree on every fixture in `fixtures/fixtures.json`.
- Do not loosen a test tolerance to make a test pass. If an estimate is unstable, fix the estimate.
- No runtime dependencies in `web/`. The web library is plain TypeScript; the demo uses Vite to build and Vitest to test.
- Plain words in comments and user-facing text. Say what the code does, not why it was written.

## Making a change

1. Run the Swift tests:

   ```sh
   swift test
   ```

2. Run the web tests and build:

   ```sh
   cd web
   npm install
   npm test
   npm run build
   ```

3. If you change the analysis or the sequence, regenerate the fixtures by running the Swift tests. They rewrite `fixtures/fixtures.json`, and the web tests then check the port against them.
4. If you change a computed result, explain in your pull request what changed and why, with before and after numbers.

## What the tests cover

- `SoundCheckSequenceTests`: schedule, profiles, rendering, re-tests.
- `SoundCheckAnalysisTests`: one hand-built 5.1 room, each rule of the analysis, the subwoofer, phone movement, same-source detection, re-tests.
- `SoundCheckRoomSuiteTests`: many synthetic rooms (reverberation time, noise, layout, one speaker off), with arrival and level tolerances.
- `SoundCheckLiveAnalyzerTests`: the live analyzer, fed in chunks, against the final analysis.
- `FixturesTests`: writes the shared fixtures for the web tests.
- `web/test`: the TypeScript port against the fixtures and on its own synthetic recordings.

## Reporting a problem

Open an issue with what you did, what you expected and what you saw. If you can, include a small recording or the room settings that showed the problem. Do not include recordings of other people.
