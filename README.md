# RoomCheck

RoomCheck finds each surround speaker's distance, level and timing from one phone recording of test sweeps, and says which speakers are missing.

**[Try it in your browser](https://dan-gutierrez.github.io/roomcheck/)**

![demo](docs/demo.png)

## What it does

You play a short sequence of sweeps on the surround system and record it once with a phone at the listening spot. From that one recording RoomCheck works out, for each speaker:

- how far it is from the reference speaker, in metres;
- its level in dB relative to the other speakers;
- its arrival time in milliseconds relative to the reference speaker;
- whether it was heard at all, or is missing;
- optionally, how long the room reverberates and whether the phone moved during the take.

There is a Swift package and a TypeScript port that runs in a browser with no runtime dependencies and makes no network requests.

## Install

Swift (macOS 14 or later, Swift 5.9 or later): add this package to `Package.swift`:

```swift
.package(url: "https://github.com/dan-gutierrez/roomcheck.git", from: "0.1.0")
```

TypeScript, in `web/`:

```sh
cd web
npm install
npm run build
```

`npm run build` writes the library to `web/dist/` and the demo page to `web/site/`.

RoomCheck is not published on npm, so `import ... from 'roomcheck'` works only after building from a clone as above, for example by importing the built `web/dist/roomcheck.js`.

## Run the demo

```sh
cd web
npm install
npm run dev
```

Open the address Vite prints. The room plan tab needs no microphone and no server: it synthesises the recording a phone would make and analyses it in your browser. The microphone tab plays the sweeps and records them only after you click start. To build the static page instead, run `npm run build` and serve `web/site/`.

## Example: Swift

```swift
import RoomCheck

let seq = SoundCheckSequence(layout: .fiveOne, profile: .standard)!
let played = seq.renderChannels()                  // 6 buffers of totalSamples

// record the room: mono samples at seq.sampleRate, in a [Float]
let recording: [Float] = recordTheRoom(played)
let result = SoundCheckAnalysis.analyze(recording: recording, sequence: seq)
for s in result.speakers {
    print(s.speaker.name, s.missing, s.arrivalMs as Any, s.levelDb as Any)
}
let metres = result.distancesM(referenceDistanceM: 3.0)
print(metres)
```

## Example: TypeScript

```ts
import { FIVE_ONE, createSequence, analyze, distancesM } from './web/dist/roomcheck.js'

const seq = createSequence(FIVE_ONE, 'standard')!
const recording: Float32Array = await recordTheRoom()   // mono at seq.sampleRate
const result = analyze(recording, seq)
for (const s of result.speakers) {
  console.log(s.speaker, s.missing, s.arrivalMs, s.levelDb)
}
const metres = distancesM(result, 3.0)
console.log(metres)
```

## How it works

The sequence is an exponential (logarithmic) sine sweep. It plays one sweep on all channels at once (a sync), then one sweep per speaker in tone order, with the subwoofer getting its own low sweep, then a second sync and a tail of silence. The syncs let the analysis line the recording up with the schedule without any clock sync: it searches for the alignment that hears both syncs. Every arrival is then measured relative to a reference speaker, so a constant recording delay cancels out.

Each speaker's sweep is compared with the known sweep by deconvolution, which gives the room's impulse response from that speaker to the phone. A speaker counts as heard when its peak stands well over the noise and over the echo of the previous speaker. Its arrival is the earliest peak close to the loudest one, so an early reflection is not taken for the direct sound. Its level is the energy around that peak. The subwoofer is handled separately in its own low band, because a full-range sweep through a real subwoofer says little about its level.

The closing sync is compared with the opening one to estimate whether the phone moved. If every heard speaker arrived and sounded the same, the analysis says so (a soundbar, or a receiver sending the same sound everywhere).

The implementation is a direct port: the TypeScript version reproduces the same algorithms and constants, in double precision where the Swift uses single precision. `fixtures/fixtures.json` holds synthetic recordings and the Swift analysis's verdicts on them; the TypeScript tests check the port agrees.

## Limits

- All thresholds were checked on synthetic rooms only, not on real hardware. Real microphones, rooms and speakers may behave differently.
- The subwoofer's level is read in a low band and is less reliable than the other speakers' levels.
- The QUICK profile is defined but has not been checked against real hardware.
- The microphone tab of the demo plays the sweeps through the device's speakers. A phone's or laptop's own microphone processing, speaker response and small speakers limit accuracy there. Treat it as a rough check.
- The Swift package depends on Apple's Accelerate framework and builds on macOS only.

## Tests

Swift:

```sh
swift test
```

The fixture-writing test regenerates `fixtures/fixtures.json` (it is checked in, so the web tests can run without Swift).

TypeScript:

```sh
cd web
npm install
npm test
npm run build
```

The web tests compare the port with the Swift fixtures. Tolerance: arrival within 1 sample at 48 kHz (0.0209 ms), the subwoofer's arrival within 0.5 ms, level within 0.1 dB, phone movement within 2 cm, room RT60 within 0.05 s.

## License

MIT. See [LICENSE](LICENSE).
