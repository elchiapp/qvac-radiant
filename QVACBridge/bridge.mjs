import bareProcess from 'bare-process'
import fs from 'bare-fs'
import path from 'bare-path'
import crypto from 'bare-crypto'
import { Buffer } from 'bare-buffer'
import {
  QWEN3_5_2B_MULTIMODAL_Q4_K_M,
  QWEN3_5_4B_MULTIMODAL_Q4_K_M,
  QWEN3_5_9B_MULTIMODAL_Q4_K_M,
  QWEN3_6_27B_MULTIMODAL_Q4_K_XL,
  QWEN3_6_35B_A3B_MULTIMODAL_Q4_K_M,
  QWEN3_8_27B_MULTIMODAL_UD_Q4_K_XL,
  PARAKEET_TDT_0_6B_V3_Q8_0,
  PARAKEET_SORTFORMER_4SPK_V2_1_Q8_0,
  OCR_LATIN,
  OCR_CRAFT,
  downloadAsset,
  getLoadedModelInfo,
  getModelInfo,
  close,
  plugins
} from '@qvac/inference'
import { llmPlugin } from '@qvac/inference/llamacpp-completion/plugin'
import { parakeetPlugin } from '@qvac/inference/parakeet-transcription/plugin'
import { ocrPlugin } from '@qvac/inference/ggml-ocr/plugin'
import { stream as engineStream } from '@qvac/inference/engine'
import { structuredResponseFormat } from './structured-output.mjs'
import { parseSpeakerTurns } from './diarization.mjs'
import { FabricSpeech } from './fabric-speech.mjs'
import { speechOptions, speechConfiguration, speechFingerprint, pcmSummary, speechStatsDelta, speechDiagnostics, configureSpeechEnvironment, TRANSCRIBEPSY_SOURCE } from './speech-options.mjs'
import { models as modelCatalog } from '@qvac/inference/models'
import { SelectedAssets, exactLanguageSource } from './selected-assets.mjs'

globalThis.process = bareProcess
const sdkVersion = JSON.parse(fs.readFileSync(path.join(bareProcess.cwd(), 'node_modules/@qvac/inference/package.json'), 'utf8')).version

const selectedAssets = new SelectedAssets({ fs, path, crypto, Buffer,
  root: bareProcess.env.DROPSIFT_QVAC_MODEL_ROOT ?? JSON.parse(fs.readFileSync(bareProcess.env.QVAC_CONFIG_PATH, 'utf8')).cacheDirectory,
  download: (source, onProgress) => downloadAsset({ assetSrc: source, onProgress,
    requireHttpChecksum: true, requireSecureTransport: true }) })
function assetOptions (params, onProgress) { return { allowDownloads: params.allowDownloads === true, onProgress } }

async function stageSelectedEncoder (source, params, onProgress) {
  const root = path.join(selectedAssets.root, 'parakeet-selected-coreml')
  const files = [['PARAKEET_TDT_COREMLDATA', 'analytics/coremldata.bin'], ['PARAKEET_TDT_COREMLDATA_1', 'coremldata.bin'],
    ['PARAKEET_TDT_METADATA', 'metadata.json'], ['PARAKEET_TDT_MODEL', 'model.mil'], ['PARAKEET_TDT_WEIGHT', 'weights/weight.bin']]
  for (const [name, relative] of files) {
    const entry = modelCatalog.find(entry => entry.name === name)
    if (!entry) throw new Error(`[MODEL_SETUP_REQUIRED] Encoder asset unavailable: ${name}`)
    const descriptor = { ...entry, src: `registry://${entry.registrySource}/${entry.registryPath}` }
    const local = await selectedAssets.require(descriptor, assetOptions(params, onProgress))
    const target = path.join(root, 'parakeet-tdt-0.6b-v3-encoder.mlmodelc', relative)
    fs.mkdirSync(path.dirname(target), { recursive: true })
    if (!selectedAssets.valid(target, descriptor)) {
      if (fs.existsSync(target)) throw new Error(`[MODEL_SETUP_REQUIRED] Staged encoder is damaged: ${name}`)
      fs.linkSync(local, target)
    }
  }
  const target = path.join(root, 'parakeet-tdt-0.6b-v3.q8_0.gguf')
  if (!fs.existsSync(target)) fs.linkSync(source, target)
  if (!selectedAssets.valid(target, PARAKEET_TDT_0_6B_V3_Q8_0)) throw new Error('[MODEL_SETUP_REQUIRED] Staged Parakeet weights are damaged')
  return target
}

const {
  completion,
  loadModel,
  ocr,
  transcribe,
  unloadModel
} = plugins([
  llmPlugin,
  parakeetPlugin,
  ocrPlugin
])

const protocolPrefix = '__DROPSIFT_QVAC__'
const loaded = {
  llm: null,
  transcription: null,
  diarization: null,
  ocr: null
}
const selectedParams = {}

async function verifySelected (kind) {
  const params = selectedParams[kind]
  if (!params) throw new Error('[MODEL_SETUP_REQUIRED] No selected model was prepared')
  if (kind === 'llm') await selectedAssets.require(exactLanguageSource(params.modelID, llmModelsById))
  else if (kind === 'ocr') {
    await selectedAssets.require(OCR_LATIN)
    await selectedAssets.require(OCR_CRAFT)
  } else if (kind === 'diarization') await selectedAssets.require(PARAKEET_SORTFORMER_4SPK_V2_1_Q8_0)
  else {
    const options = speechOptions(params)
    const descriptor = options.model === 'transcribepsy' ? TRANSCRIBEPSY_SOURCE : PARAKEET_TDT_0_6B_V3_Q8_0
    const source = options.modelPath ?? await selectedAssets.require(descriptor)
    if (options.modelPath && !selectedAssets.valid(source, descriptor)) throw new Error('[MODEL_SETUP_REQUIRED] Selected speech file changed')
    if (options.acceleration === 'coreml') await stageSelectedEncoder(source, {}, () => {})
  }
}
const loading = {
  llm: null,
  transcription: null,
  diarization: null,
  ocr: null
}
const directSpeech = { transcription: null, diarization: null }
const speechKeys = { transcription: null, diarization: null }
const preparedSpeechOptions = { transcription: null, diarization: null }
const preparingSpeechKeys = { transcription: null, diarization: null }
const resolvedSpeechSources = new Map()
let previousSDKSpeechStats

function applySpeechEnvironment (options) {
  // Eligible Core ML encoder stages can use CPU/ANE; this does not prove ANE
  // execution. Decoder execution remains CPU. No global OS setting is changed.
  configureSpeechEnvironment(bareProcess.env, options)
}

async function localSpeechSource (source, name, config, onProgress) {
  if (typeof source === 'string' && source.startsWith('/')) return source
  const key = JSON.stringify(source)
  const remembered = resolvedSpeechSources.get(key)
  if (remembered && fs.existsSync(remembered)) return remembered
  if (name) {
    const info = await getModelInfo({ name })
    const file = info.cacheFiles.find(file => file.isCached && file.path.endsWith('.gguf'))
    if (file) { resolvedSpeechSources.set(key, file.path); return file.path }
  }
  // Public SDK asset management is still used to stage/checksum downloads.
  // Inference below uses the addon directly. This one-time staging cost is
  // separate from measured warm direct-addon inference in the benchmark.
  const temporary = await loadModel({ modelSrc: source, modelType: 'parakeet-transcription', modelConfig: config, onProgress })
  try {
    const info = await getLoadedModelInfo({ modelId: temporary })
    if (!info.path) throw new Error('The speech download has no local model path')
    resolvedSpeechSources.set(key, info.path)
    return info.path
  } finally { await unloadModel({ modelId: temporary, clearStorage: false }) }
}

const llmModels = {
  '2B': QWEN3_5_2B_MULTIMODAL_Q4_K_M,
  '4B': QWEN3_5_4B_MULTIMODAL_Q4_K_M,
  '9B': QWEN3_5_9B_MULTIMODAL_Q4_K_M,
  '27B': QWEN3_6_27B_MULTIMODAL_Q4_K_XL,
  '35B': QWEN3_6_35B_A3B_MULTIMODAL_Q4_K_M
}

const llmModelsById = {
  'mlx-community/Qwen3.5-2B-4bit': QWEN3_5_2B_MULTIMODAL_Q4_K_M,
  'mlx-community/Qwen3.5-4B-4bit': QWEN3_5_4B_MULTIMODAL_Q4_K_M,
  'mlx-community/Qwen3.5-9B-4bit': QWEN3_5_9B_MULTIMODAL_Q4_K_M,
  'mlx-community/Qwen3.6-27B-4bit': QWEN3_6_27B_MULTIMODAL_Q4_K_XL,
  'mlx-community/Qwen3.6-35B-A3B-4bit': QWEN3_6_35B_A3B_MULTIMODAL_Q4_K_M,
  'mlx-community/Qwen3.8-27B-4bit': QWEN3_8_27B_MULTIMODAL_UD_Q4_K_XL
}

function send (value) {
  bareProcess.stdout.write(protocolPrefix + JSON.stringify(value) + '\n')
}

function errorMessage (error) {
  if (error instanceof Error) return error.message
  return String(error)
}

async function prepareModel (kind, id, detail, loader) {
  if (loaded[kind]) {
    send({ id, type: 'result', model: loaded[kind] })
    return
  }

  let entry = loading[kind]
  if (!entry) {
    const listeners = new Set()
    let lastPercentage = -1
    const task = Promise.resolve().then(() => loader(progress => {
      const percentage = Math.max(
        0,
        Math.min(100, progress.percentage ?? 0)
      )
      // Registry downloads report every tiny block. A quarter-percent update
      // keeps the UI smooth without flooding the bridge with tens of thousands
      // of redundant JSON messages.
      if (percentage < 100 && percentage - lastPercentage < 0.25) return
      lastPercentage = percentage
      for (const listener of listeners) {
        send({
          id: listener,
          type: 'progress',
          percentage,
          downloaded: progress.downloaded,
          total: progress.total,
          detail
        })
      }
    })).then(modelId => {
      loaded[kind] = modelId
      return modelId
    }).finally(() => {
      if (loading[kind]?.task === task) loading[kind] = null
    })
    entry = { listeners, task }
    loading[kind] = entry
  }

  entry.listeners.add(id)
  try {
    const modelId = await entry.task
    send({ id, type: 'result', model: modelId })
  } finally {
    entry.listeners.delete(id)
  }
}

async function unload (kind) {
  const modelId = loaded[kind]
  if (!modelId) return
  loaded[kind] = null
  if (kind === 'transcription') previousSDKSpeechStats = undefined
  if (directSpeech[kind]) {
    const model = directSpeech[kind]
    directSpeech[kind] = null
    speechKeys[kind] = null
    await model.destroy()
    return
  }
  await unloadModel({ modelId, clearStorage: false })
  if (kind in speechKeys) speechKeys[kind] = null
}

async function prepareLLM (id, params) {
  const requested = exactLanguageSource(params.modelID ?? llmModels[params.modelSize]?.name,
    params.modelID ? llmModelsById : Object.fromEntries(Object.values(llmModels).map(source => [source.name, source])))
  if (loaded.llm && selectedParams.llm?.modelID !== params.modelID) await unload('llm')
  await prepareModel(
    'llm',
    id,
    'Downloading QVAC language model',
    async onProgress => loadModel({
      modelSrc: await selectedAssets.require(requested, assetOptions(params, onProgress)),
      modelType: 'llamacpp-completion',
      modelConfig: {
        ctx_size: Math.max(16384, Math.min(262144, params.contextTokens ?? 32768)),
        temp: 0.4,
        top_p: 0.8,
        top_k: 20,
        repeat_penalty: 1.05,
        gpu_layers: 999,
        reasoning_budget: 0
      },
      onProgress
    })
  )
  selectedParams.llm = { ...params, modelID: params.modelID ?? Object.keys(llmModelsById).find(key => llmModelsById[key] === requested) }
  await verifySelected('llm')
}

async function complete (id, params) {
  await verifySelected('llm')
  if (!loaded.llm) throw new Error('QVAC language model is not loaded.')
  const history = [
    { role: 'system', content: (params.systemPrompt ?? '') + '\n/no_think' },
    ...(params.messages ?? []).map(message => ({
      role: message.role,
      content: message.content
    }))
  ]
  const run = completion({
    modelId: loaded.llm,
    history,
    stream: true,
    captureThinking: true,
    toolDialect: 'qwen35',
    responseFormat: structuredResponseFormat(params.responseFormat),
    generationParams: {
      predict: params.maxTokens ?? 2048,
      temp: 0.4,
      top_p: 0.8,
      top_k: 20,
      repeat_penalty: 1.05,
      reasoning_budget: 0
    }
  })
  let text = ''
  for await (const event of run.events) {
    if (event.type !== 'contentDelta' || !event.text) continue
    text += event.text
    send({ id, type: 'token', text: event.text })
  }
  const final = await run.final
  const content = final.content || text
  if (!text && content) send({ id, type: 'token', text: content })
  send({ id, type: 'result', text: content })
}

async function prepareTranscription (id, params = {}) {
  const options = speechOptions(params)
  const key = speechFingerprint(options)
  if (preparingSpeechKeys.transcription && preparingSpeechKeys.transcription !== key) {
    throw new Error('Another speech configuration is still loading. Retry after preparation completes.')
  }
  preparingSpeechKeys.transcription = key
  try {
    if (loaded.transcription && speechKeys.transcription !== key) await unload('transcription')
    applySpeechEnvironment(options)
    await prepareModel(
      'transcription',
      id,
      options.model === 'transcribepsy' ? 'Downloading QVAC TranscribePsy speech model' : 'Downloading QVAC Parakeet speech model',
      async onProgress => {
        // Registry downloads can include Core ML companions automatically. Do not
        // let cache contents silently override the measured Metal default.
        let source = options.modelPath ?? await selectedAssets.require(
          options.model === 'transcribepsy' ? TRANSCRIBEPSY_SOURCE : PARAKEET_TDT_0_6B_V3_Q8_0,
          assetOptions(params, onProgress))
        if (options.acceleration === 'coreml') source = await stageSelectedEncoder(source, params, onProgress)
        const config = speechConfiguration(options)
        if (options.route === 'fabricDirect') {
          const local = source
          const model = new FabricSpeech(local, options)
          try { await model.load() } catch (error) { await model.destroy().catch(() => {}); throw error }
          directSpeech.transcription = model
          return `fabric-direct:${options.model}:${options.acceleration}`
        }
        return loadModel({
          modelSrc: source,
          modelType: 'parakeet-transcription',
          modelConfig: config,
          onProgress
        })
      }
    )
    speechKeys.transcription = key
    preparedSpeechOptions.transcription = options
    selectedParams.transcription = params
    await verifySelected('transcription')
  } finally { if (preparingSpeechKeys.transcription === key) preparingSpeechKeys.transcription = null }
}

async function transcribeAudio (id, params) {
  await verifySelected('transcription')
  if (!loaded.transcription) {
    throw new Error('QVAC transcription model is not loaded.')
  }
  applySpeechEnvironment(preparedSpeechOptions.transcription ?? speechOptions())
  const summary = pcmSummary(fs.readFileSync(params.audioPath))
  if (summary.silent) {
    send({ id, type: 'result', segments: [], stats: { totalSamples: summary.samples, audioDurationMs: summary.durationMs },
      diagnostics: { speechRoute: preparedSpeechOptions.transcription?.route, bypassReason: 'digital-silence' } })
    return
  }
  if (directSpeech.transcription) {
    send({ id, type: 'result', ...await directSpeech.transcription.transcribe(params.audioPath) })
    return
  }
  const segments = []
  let stats
  let diagnostics
  for await (const event of engineStream({
    type: 'transcribe',
    modelId: loaded.transcription,
    audioChunk: { type: 'filePath', value: params.audioPath },
    metadata: true,
    requestId: id
  })) {
    if (event.segment?.text?.trim()) {
      segments.push({
        startMs: Math.round(event.segment.startMs ?? 0),
        endMs: Math.round(event.segment.endMs ?? params.audioDurationMs ?? 0),
        text: event.segment.text
      })
    }
    if (event.stats) stats = event.stats
    if (event.diagnostics) diagnostics = event.diagnostics
  }
  send({
    id,
    type: 'result',
    segments,
    stats: speechStatsDelta(stats, previousSDKSpeechStats),
    rawStats: stats,
    diagnostics: speechDiagnostics(stats, { ...diagnostics, speechRoute: 'sdk', requestedAcceleration: preparedSpeechOptions.transcription?.acceleration })
  })
  previousSDKSpeechStats = stats
}

async function prepareDiarization (id, params = {}) {
  const options = speechOptions({ ...params, speechModel: 'parakeet', speechAcceleration: params.speechAcceleration === 'cpu' ? 'cpu' : 'metal' })
  const key = speechFingerprint(options)
  if (preparingSpeechKeys.diarization && preparingSpeechKeys.diarization !== key) {
    throw new Error('Another speaker configuration is still loading. Retry after preparation completes.')
  }
  preparingSpeechKeys.diarization = key
  try {
    if (loaded.diarization && speechKeys.diarization !== key) await unload('diarization')
    applySpeechEnvironment(options)
    await prepareModel(
      'diarization',
      id,
      'Downloading QVAC speaker model',
      async onProgress => {
        const config = speechConfiguration(options)
        const source = await selectedAssets.require(PARAKEET_SORTFORMER_4SPK_V2_1_Q8_0, assetOptions(params, onProgress))
        if (options.route === 'fabricDirect') {
          const local = source
          const model = new FabricSpeech(local, options)
          try { await model.load() } catch (error) { await model.destroy().catch(() => {}); throw error }
          directSpeech.diarization = model
          return 'fabric-direct:sortformer'
        }
        return loadModel({
        modelSrc: source,
        modelType: 'parakeet-transcription',
        modelConfig: config,
        onProgress
      }) }
    )
    speechKeys.diarization = key
    preparedSpeechOptions.diarization = options
    selectedParams.diarization = params
    await verifySelected('diarization')
  } finally { if (preparingSpeechKeys.diarization === key) preparingSpeechKeys.diarization = null }
}

async function diarizeAudio (id, params) {
  await verifySelected('diarization')
  if (!loaded.diarization) {
    throw new Error('QVAC diarization model is not loaded.')
  }
  applySpeechEnvironment(preparedSpeechOptions.diarization ?? speechOptions())
  const result = directSpeech.diarization
    ? (await directSpeech.diarization.transcribe(params.audioPath)).segments.map(segment => segment.text).join('\n')
    : await transcribe({
    modelId: loaded.diarization,
    audioChunk: params.audioPath
  })
  const turns = parseSpeakerTurns(result, params.audioDurationMs ?? Infinity)
  if (!turns.length && /Speaker\s+\d+:/i.test(result)) {
    throw new Error('QVAC returned an unrecognized speaker timeline; no speaker labels were changed.')
  }
  send({ id, type: 'result', turns, text: result })
}

async function prepareOCR (id, params = {}) {
  await prepareModel(
    'ocr',
    id,
    'Downloading QVAC OCR model',
    async onProgress => loadModel({
      modelSrc: await selectedAssets.require(OCR_LATIN, assetOptions(params, onProgress)),
      modelType: 'ggml-ocr',
      modelConfig: {
        detectorModelSrc: await selectedAssets.require(OCR_CRAFT, assetOptions(params, onProgress)),
        magRatio: 1.5,
        defaultRotationAngles: [90, 180, 270],
        contrastRetry: true,
        lowConfidenceThreshold: 0.35,
        recognizerBatchSize: 1,
        backendDevice: 'metal'
      },
      onProgress
    })
  )
  selectedParams.ocr = params
  await verifySelected('ocr')
}

async function extractImageText (id, params) {
  await verifySelected('ocr')
  if (!loaded.ocr) throw new Error('QVAC OCR model is not loaded.')
  const result = ocr({
    modelId: loaded.ocr,
    image: params.imagePath,
    options: { paragraph: false }
  })
  const blocks = await result.blocks
  send({
    id,
    type: 'result',
    blocks: blocks.map(block => ({
      text: block.text,
      confidence: block.confidence
    }))
  })
}

async function handle (request) {
  const { id, method, params = {} } = request
  try {
    switch (method) {
      case 'modelAvailabilityStats':
        send({ id, type: 'result', text: JSON.stringify({ downloadRequests: selectedAssets.downloadRequests }) })
        break
      case 'ping':
        send({ id, type: 'result', text: `QVAC inference ${sdkVersion} ready` })
        break
      case 'prepareLLM':
        await prepareLLM(id, params)
        break
      case 'complete':
        await complete(id, params)
        break
      case 'prepareTranscription':
        await prepareTranscription(id, params)
        break
      case 'prepareSpeechAssets': {
        const source = params.speechModelPath ?? await selectedAssets.require(PARAKEET_TDT_0_6B_V3_Q8_0, assetOptions(params))
        const model = await stageSelectedEncoder(source, params, () => {})
        send({ id, type: 'result', model })
        break
      }
      case 'transcribe':
        await transcribeAudio(id, params)
        break
      case 'prepareDiarization':
        await prepareDiarization(id, params)
        break
      case 'diarize':
        await diarizeAudio(id, params)
        break
      case 'prepareOCR':
        await prepareOCR(id, params)
        break
      case 'extractImageText':
        await extractImageText(id, params)
        break
      case 'unloadLLM':
        await unload('llm')
        send({ id, type: 'result' })
        break
      case 'unloadTranscription':
        await unload('transcription')
        send({ id, type: 'result' })
        break
      case 'unloadDiarization':
        await unload('diarization')
        send({ id, type: 'result' })
        break
      case 'unloadOCR':
        await unload('ocr')
        send({ id, type: 'result' })
        break
      case 'shutdown':
        await unload('ocr')
        await unload('diarization')
        await unload('transcription')
        await unload('llm')
        await close()
        send({ id, type: 'result' })
        break
      default:
        throw new Error(`Unknown QVAC bridge method: ${method}`)
    }
  } catch (error) {
    send({ id, type: 'error', error: errorMessage(error) })
  }
}

let input = ''
bareProcess.stdin.on('data', chunk => {
  input += chunk.toString()
  while (true) {
    const newline = input.indexOf('\n')
    if (newline < 0) break
    const line = input.slice(0, newline).trim()
    input = input.slice(newline + 1)
    if (!line) continue
    try {
      void handle(JSON.parse(line))
    } catch (error) {
      send({ id: '', type: 'error', error: errorMessage(error) })
    }
  }
})
bareProcess.stdin.on('end', () => bareProcess.exit(0))
bareProcess.stdin.on('error', () => bareProcess.exit(1))
bareProcess.stdin.resume()
send({ id: 'startup', type: 'ready', text: 'QVAC bridge ready' })
