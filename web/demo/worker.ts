// Runs the synthesis and the analysis off the main thread so dragging stays
// smooth. Receives a room state, returns the analysis and the found distances.

import { FIVE_ONE, analyze, createSequence, distancesM, type AnalysisResult, type Speaker } from '../src/index'
import { synthesize, type RoomState } from './room'

export interface WorkRequest {
  id: number
  room: RoomState
}

export interface WorkResponse {
  id: number
  result: AnalysisResult
  truthM: Partial<Record<Speaker, number>>
  foundM: Partial<Record<Speaker, number>>
  seconds: number
}

const sequence = createSequence(FIVE_ONE, 'standard')
if (!sequence) throw new Error('could not build the sequence')

const ctx = self as unknown as {
  onmessage: ((ev: MessageEvent<WorkRequest>) => void) | null
  postMessage: (message: WorkResponse) => void
}

ctx.onmessage = (ev: MessageEvent<WorkRequest>) => {
  const { id, room } = ev.data
  const { recording, truthM } = synthesize(room, sequence, 12345)
  const result = analyze(recording, sequence, 'L')
  const ref = result.referenceSpeaker
  const refTrue = ref ? truthM[ref] : undefined
  const foundM = ref && refTrue !== undefined ? distancesM(result, refTrue) : {}
  ctx.postMessage({ id, result, truthM, foundM, seconds: recording.length / sequence.sampleRate })
}
