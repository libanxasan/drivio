import { createClient } from 'supabase'

const bucketName = 'driving-telemetry'
const maxCompressedBytes = 4 * 1024 * 1024 // 4 MiB
const maxDecompressedBytes = 8 * 1024 * 1024 // 8 MiB
const validChunkTypes = new Set([
  'continuous',
  'eventEvidence',
  'hourlyAggregate',
  'route',
  'tripManifest',
])
const safeIdPattern = /^[A-Za-z0-9._:-]{1,128}$/

class HttpError extends Error {
  constructor(
    public readonly status: number,
    message: string,
  ) {
    super(message)
  }
}

function requiredHeader(request: Request, name: string): string {
  const value = request.headers.get(name)
  if (!value || value.length > 128) {
    throw new HttpError(400, `Missing or invalid required header: ${name}`)
  }
  return value
}

function requireSafeId(value: string, name: string): string {
  if (!safeIdPattern.test(value) || value === '.' || value === '..' || value.includes('..')) {
    throw new HttpError(400, `Invalid identifier header: ${name}`)
  }
  return value
}

function parseNonNegativeInteger(value: string, name: string): number {
  if (!/^\d+$/.test(value)) {
    throw new HttpError(400, `Invalid integer header: ${name}`)
  }
  const parsed = Number(value)
  if (!Number.isSafeInteger(parsed)) {
    throw new HttpError(400, `Invalid integer header: ${name}`)
  }
  return parsed
}

function toIso(timestampMillis: number): string {
  return new Date(timestampMillis).toISOString()
}

async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes)
  return Array.from(new Uint8Array(digest))
    .map((value) => value.toString(16).padStart(2, '0'))
    .join('')
}

async function readLimitedStream(
  stream: ReadableStream<Uint8Array>,
  maxBytes: number,
  tooLargeMessage: string,
): Promise<Uint8Array> {
  const reader = stream.getReader()
  const parts: Uint8Array[] = []
  let total = 0
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      total += value.byteLength
      if (total > maxBytes) {
        await reader.cancel()
        throw new HttpError(413, tooLargeMessage)
      }
      parts.push(value)
    }
  } finally {
    reader.releaseLock()
  }
  const result = new Uint8Array(total)
  let offset = 0
  for (const part of parts) {
    result.set(part, offset)
    offset += part.byteLength
  }
  return result
}

async function readCompressedBody(request: Request): Promise<Uint8Array> {
  const contentLength = request.headers.get('content-length')
  if (contentLength !== null && Number(contentLength) > maxCompressedBytes) {
    throw new HttpError(413, 'Compressed telemetry payload exceeds 4 MiB limit')
  }
  if (!request.body) {
    throw new HttpError(400, 'Missing telemetry payload')
  }
  const bytes = await readLimitedStream(
    request.body,
    maxCompressedBytes,
    'Compressed telemetry payload exceeds 4 MiB limit',
  )
  if (bytes.byteLength === 0) {
    throw new HttpError(400, 'Missing telemetry payload')
  }
  return bytes
}

async function decodeGzipJson(bytes: Uint8Array): Promise<Record<string, unknown>> {
  const decompressedStream = new Blob([bytes])
    .stream()
    .pipeThrough(new DecompressionStream('gzip'))
  const decompressed = await readLimitedStream(
    decompressedStream,
    maxDecompressedBytes,
    'Decompressed telemetry payload exceeds 8 MiB limit',
  )
  const text = new TextDecoder().decode(decompressed)
  const value: unknown = JSON.parse(text)
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new HttpError(422, 'Trip manifest payload must be a JSON object')
  }
  return value as Record<string, unknown>
}

async function ensureOwnedTrip(
  admin: ReturnType<typeof createClient>,
  userId: string,
  tripId: string,
): Promise<void> {
  const { data: existingTrip, error: selectError } = await admin
    .from('driving_telemetry_trips')
    .select('id, user_id')
    .eq('id', tripId)
    .maybeSingle()
  if (selectError) throw selectError

  if (existingTrip) {
    if (existingTrip.user_id !== userId) {
      throw new HttpError(403, 'Trip belongs to another user')
    }
    // Preserve existing status (never reopen a closed trip on late chunk arrival).
    const { error: touchError } = await admin
      .from('driving_telemetry_trips')
      .update({ updated_at: new Date().toISOString() })
      .eq('id', tripId)
      .eq('user_id', userId)
    if (touchError) throw touchError
    return
  }

  const { error: insertError } = await admin
    .from('driving_telemetry_trips')
    .insert({
      id: tripId,
      user_id: userId,
      status: 'recording',
      updated_at: new Date().toISOString(),
    })

  if (!insertError) return
  // Handle concurrent first-chunk insert race by re-checking ownership.
  if (insertError.code === '23505') {
    const { data: racedTrip, error: reselectError } = await admin
      .from('driving_telemetry_trips')
      .select('id, user_id')
      .eq('id', tripId)
      .maybeSingle()
    if (reselectError) throw reselectError
    if (!racedTrip || racedTrip.user_id !== userId) {
      throw new HttpError(403, 'Trip belongs to another user')
    }
    return
  }
  throw insertError
}

async function applyTripManifest(
  admin: ReturnType<typeof createClient>,
  userId: string,
  tripId: string,
  bytes: Uint8Array,
): Promise<void> {
  const manifest = await decodeGzipJson(bytes)
  if (manifest.tripId !== tripId) {
    throw new HttpError(422, 'Trip manifest identifier mismatch')
  }

  const startedAtMillis = Number(manifest.startedAtMillis)
  const endedAtMillis = Number(manifest.endedAtMillis)
  if (
    !Number.isSafeInteger(startedAtMillis) ||
    !Number.isSafeInteger(endedAtMillis) ||
    endedAtMillis < startedAtMillis
  ) {
    throw new HttpError(422, 'Trip manifest timestamps are invalid')
  }

  const telemetry = manifest.telemetry
  const metadata =
    telemetry && typeof telemetry === 'object' && !Array.isArray(telemetry)
      ? telemetry
      : {}

  const { error } = await admin
    .from('driving_telemetry_trips')
    .update({
      started_at: toIso(startedAtMillis),
      ended_at: toIso(endedAtMillis),
      status: 'closed',
      metadata,
      updated_at: new Date().toISOString(),
    })
    .eq('id', tripId)
    .eq('user_id', userId)

  if (error) throw error
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method !== 'POST') {
    return Response.json({ message: 'Method not allowed' }, { status: 405 })
  }

  try {
    const authorization = requiredHeader(request, 'authorization')
    const supabaseUrl = Deno.env.get('SUPABASE_URL')!
    const publishableKey = Deno.env.get('SUPABASE_ANON_KEY')!
    const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!

    const userClient = createClient(supabaseUrl, publishableKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false, autoRefreshToken: false },
    })
    const { data: userData, error: userError } = await userClient.auth.getUser()
    if (userError || !userData.user) {
      return Response.json({ message: 'Unauthorized' }, { status: 401 })
    }

    const user = userData.user
    const tripId = requireSafeId(requiredHeader(request, 'x-trip-id'), 'x-trip-id')
    const requestedUserId = requiredHeader(request, 'x-user-id')
    if (requestedUserId !== user.id) {
      return Response.json({ message: 'User identifier mismatch' }, { status: 403 })
    }

    const chunkId = requireSafeId(requiredHeader(request, 'x-chunk-id'), 'x-chunk-id')
    const chunkIndex = parseNonNegativeInteger(
      requiredHeader(request, 'x-chunk-index'),
      'x-chunk-index',
    )
    const chunkType = requiredHeader(request, 'x-chunk-type')
    if (!validChunkTypes.has(chunkType)) {
      throw new HttpError(400, 'Invalid x-chunk-type')
    }
    const payloadFormat = requiredHeader(request, 'x-payload-format')
    const expectedFormat =
      chunkType === 'route' || chunkType === 'tripManifest'
        ? 'json'
        : 'compact-binary'
    if (payloadFormat !== expectedFormat) {
      throw new HttpError(400, 'Invalid x-payload-format for chunk type')
    }
    const schemaVersion = parseNonNegativeInteger(
      requiredHeader(request, 'x-schema-version'),
      'x-schema-version',
    )
    if (schemaVersion !== 1) {
      throw new HttpError(400, 'Unsupported schema version')
    }
    const expectedChecksum = requiredHeader(request, 'x-checksum-sha256').toLowerCase()
    if (!/^[a-f0-9]{64}$/.test(expectedChecksum)) {
      throw new HttpError(400, 'Invalid x-checksum-sha256')
    }
    const startedAtMillis = parseNonNegativeInteger(
      requiredHeader(request, 'x-started-at-ms'),
      'x-started-at-ms',
    )
    const endedAtMillis = parseNonNegativeInteger(
      requiredHeader(request, 'x-ended-at-ms'),
      'x-ended-at-ms',
    )
    if (endedAtMillis < startedAtMillis) {
      throw new HttpError(400, 'x-ended-at-ms precedes x-started-at-ms')
    }

    const bytes = await readCompressedBody(request)
    const actualChecksum = await sha256Hex(bytes)
    if (actualChecksum !== expectedChecksum) {
      return Response.json({ message: 'Checksum mismatch' }, { status: 422 })
    }

    const admin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    })

    await ensureOwnedTrip(admin, user.id, tripId)

    const { data: existing, error: existingError } = await admin
      .from('driving_telemetry_chunks')
      .select('id, checksum_sha256, chunk_index')
      .eq('trip_id', tripId)
      .eq('chunk_id', chunkId)
      .maybeSingle()
    if (existingError) throw existingError

    if (existing) {
      if (
        existing.checksum_sha256 !== actualChecksum ||
        existing.chunk_index !== chunkIndex
      ) {
        return Response.json(
          { message: 'Existing idempotency key has a different checksum or index' },
          { status: 409 },
        )
      }
      if (chunkType === 'tripManifest' && payloadFormat === 'json') {
        await applyTripManifest(admin, user.id, tripId, bytes)
      }
      return Response.json({
        accepted: true,
        alreadyExisted: true,
        chunkId: existing.id,
      })
    }

    const extension = payloadFormat === 'json' ? 'json.gz' : 'dtl.gz'
    const storagePath = `${user.id}/${tripId}/${chunkType}/${chunkIndex}-${chunkId}.${extension}`

    const { error: storageError } = await admin.storage
      .from(bucketName)
      .upload(storagePath, bytes, {
        contentType: 'application/octet-stream',
        upsert: false,
      })
    if (storageError) throw storageError

    const { data: inserted, error: insertError } = await admin
      .from('driving_telemetry_chunks')
      .insert({
        trip_id: tripId,
        user_id: user.id,
        chunk_id: chunkId,
        chunk_index: chunkIndex,
        chunk_type: chunkType,
        payload_format: payloadFormat,
        schema_version: schemaVersion,
        started_at: toIso(startedAtMillis),
        ended_at: toIso(endedAtMillis),
        compressed_byte_size: bytes.byteLength,
        checksum_sha256: actualChecksum,
        storage_path: storagePath,
      })
      .select('id')
      .single()

    if (insertError) {
      await admin.storage.from(bucketName).remove([storagePath])
      if (insertError.code === '23505') {
        return Response.json(
          { message: 'Conflicting trip chunk ID or chunk index' },
          { status: 409 },
        )
      }
      throw insertError
    }

    if (chunkType === 'tripManifest' && payloadFormat === 'json') {
      await applyTripManifest(admin, user.id, tripId, bytes)
    }

    return Response.json(
      {
        accepted: true,
        alreadyExisted: false,
        chunkId: inserted.id,
      },
      { status: 201 },
    )
  } catch (error) {
    if (error instanceof HttpError) {
      return Response.json({ message: error.message }, { status: error.status })
    }
    console.error(error)
    return Response.json(
      { message: 'Unable to store telemetry' },
      { status: 500 },
    )
  }
})
