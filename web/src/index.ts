// RoomCheck: from one recording of test sweeps, find each surround speaker's
// distance, level and timing, and say which are missing.
//
// Everything runs in the browser or in Node; nothing here touches the network.

export {
  ALL_SPEAKERS,
  STEREO,
  FIVE_ONE,
  SEVEN_ONE,
  forChannelCount,
  toneOrder,
  SPEED_OF_SOUND,
  delayMs,
  alignmentDelaysMs,
} from './speakers'
export type { Speaker, SpeakerLayout } from './speakers'

export {
  DEFAULT_SAMPLE_RATE,
  DEFAULT_START_HZ,
  DEFAULT_END_HZ,
  SUB_START_HZ,
  SUB_END_HZ,
  DEFAULT_RMS_DBFS,
  MAX_RMS_DBFS,
  profileTimes,
  syncChannelGainDb,
  exponentialSweep,
  inverseFilter,
  createSequence,
  createRetest,
  startSample,
  slotPitchSamples,
  totalSamples,
  syncSlots,
  renderChannels,
  renderMono,
} from './sequence'
export type { SoundCheckSequence, SequenceSlot, SlotKind, ProfileName, SequenceOptions } from './sequence'

export {
  analyze,
  analyzeWithAnchor,
  analysisFor,
  phoneMoved,
  relativeDistancesM,
  distancesM,
  alignmentDelays,
  subArrival,
  parabolic,
  sameSource,
  schroederDB,
  t20Fit,
  decayStats,
  truncatedAtNoiseFloor,
  bandEnergyDb,
  db,
  MAX_ARRIVAL_SPREAD_MS,
  SEARCH_RADIUS_MS,
  HEARD_THRESHOLD_DB,
  ONSET_THRESHOLD_DB,
  ONSET_WINDOW_MS,
  SUB_ONSET_WINDOW_MS,
  FIRST_ARRIVAL_WITHIN_DB,
  FIRST_ARRIVAL_LOOKAHEAD_SAMPLES,
  LEVEL_HALF_WIDTH_SAMPLES,
  FULL_CONFIDENCE_DB,
  SUB_BAND_HZ,
  SUB_LEVEL_HALF_WINDOW_MS,
  SUB_ENVELOPE_HZ,
  SUB_FIRST_ARRIVAL_LOOKAHEAD_MS,
  SUB_PEAK_TOLERANCE,
  MIN_OWN_DECAY_SECONDS,
  PHONE_MOVED_THRESHOLD_CM,
  MOVEMENT_MAX_LAG_MS,
  SAME_SOURCE_MIN_SPEAKERS,
  SAME_SOURCE_ARRIVAL_SPREAD_MS,
  SAME_SOURCE_LEVEL_SPREAD_DB,
  TAIL_CUT_MARGIN_DB,
  TAIL_CUT_BLOCK_SECONDS,
  TAIL_CUT_HOLD_SECONDS,
} from './analysis'
export type { AnalysisResult, SpeakerAnalysis, SyncAnalysis, DecayStats } from './analysis'

export { butterworthLowpass, butterworthHighpass, zeroPhaseLowpass, zeroPhaseHighpass, upperMedian, slidingMax } from './dsp'
export { fft, convolve, convolveSlice, nextPow2 } from './fft'
