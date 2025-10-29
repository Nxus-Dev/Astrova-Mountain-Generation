-- SDF.lua  Signed distance field for DC (mountainous terrain)

local SDF = {}

local abs = math.abs
local clamp = math.clamp
local floor = math.floor
local noise = math.noise

local DEFAULT_BASE_Y = 0

local BASE_PLATEAU          = 52.0
local BASE_FBM_FREQ         = 0.0045
local BASE_FBM_GAIN         = 0.45
local BASE_FBM_OCT          = 4
local BASE_FBM_AMP          = 64.0

local WARP_FREQ             = 0.0075
local WARP_GAIN             = 0.5
local WARP_OCT              = 3
local WARP_SCALE            = 110.0

local RIDGE_FREQ            = 0.0012
local RIDGE_GAIN            = 0.52
local RIDGE_OCT             = 5
local RIDGE_HEIGHT          = 540.0

local MASK_FREQ             = 0.0007
local MASK_THRESHOLD        = 0.32

local GLACIER_FREQ          = 0.0032
local GLACIER_GAIN          = 0.5
local GLACIER_OCT           = 2
local GLACIER_HEIGHT        = 72.0

local VALLEY_FREQ           = 0.0021
local VALLEY_GAIN           = 0.55
local VALLEY_OCT            = 3
local VALLEY_DEPTH          = 44.0

local TERRACE_STEP          = 22.0
local TERRACE_START         = 0.55

local HEIGHT_SAMPLE_GRID    = 4

local function fbm2(x: number, z: number, freq: number, gain: number, octaves: number): number
        local sum = 0.0
        local f = freq
        local amp = 1.0
        for _ = 1, octaves do
                sum += noise(x * f, 0.0, z * f) * amp
                f *= 2.0
                amp *= gain
        end
        return sum
end

local function ridge2(x: number, z: number, freq: number, gain: number, octaves: number): number
        local sum = 0.0
        local f = freq
        local amp = 1.0
        for _ = 1, octaves do
                local n = noise(x * f, 0.5, z * f)
                n = 1.0 - abs(n)
                sum += n * n * amp
                f *= 2.0
                amp *= gain
        end
        return sum
end

local function domainWarp(x: number, z: number): (number, number)
        local warp1 = fbm2(x, z, WARP_FREQ, WARP_GAIN, WARP_OCT) * WARP_SCALE
        local warp2 = fbm2(z + 137.2, x - 58.4, WARP_FREQ, WARP_GAIN, WARP_OCT) * WARP_SCALE
        return x + warp1, z + warp2
end

local function smoothMask(value: number): number
        local m = clamp(value, 0.0, 1.0)
        return m * m * (3.0 - 2.0 * m)
end

function SDF.surfaceHeight(x: number, z: number, baseY: number?): number
        baseY = baseY or DEFAULT_BASE_Y

        local warpedX, warpedZ = domainWarp(x, z)

        local rolling = fbm2(x, z, BASE_FBM_FREQ, BASE_FBM_GAIN, BASE_FBM_OCT) * BASE_FBM_AMP
        local base = baseY + BASE_PLATEAU + rolling

        local ridge = ridge2(warpedX, warpedZ, RIDGE_FREQ, RIDGE_GAIN, RIDGE_OCT)
        local maskNoise = noise(x * MASK_FREQ, 0.125, z * MASK_FREQ) * 0.5 + 0.5
        local mask = smoothMask((maskNoise - MASK_THRESHOLD) / (1.0 - MASK_THRESHOLD))

        local mountain = (ridge ^ 1.08) * RIDGE_HEIGHT * mask

        local glacier = fbm2(warpedX + 245.1, warpedZ - 87.7, GLACIER_FREQ, GLACIER_GAIN, GLACIER_OCT)
        glacier = glacier * GLACIER_HEIGHT * mask

        local valleyNoise = fbm2(x + 512.0, z - 256.0, VALLEY_FREQ, VALLEY_GAIN, VALLEY_OCT)
        local valley = valleyNoise * VALLEY_DEPTH * (1.0 - mask)

        local height = base + mountain + glacier - valley

        if mask > TERRACE_START then
                local t = (mask - TERRACE_START) / (1.0 - TERRACE_START)
                t = clamp(t, 0.0, 1.0)
                local terraced = floor(height / TERRACE_STEP + 0.5) * TERRACE_STEP
                height = height * (1.0 - t) + terraced * t
        end

        return height
end

function SDF.density(worldPos: Vector3, baseY: number)
        local h = SDF.surfaceHeight(worldPos.X, worldPos.Z, baseY)
        return worldPos.Y - h
end

function SDF.estimateHeightRange(x0: number, z0: number, size: number, baseY: number?): (number, number)
        baseY = baseY or DEFAULT_BASE_Y
        local minH = math.huge
        local maxH = -math.huge
        local samples = HEIGHT_SAMPLE_GRID
        local step = size / math.max(1, samples - 1)
        for ix = 0, samples - 1 do
                local sx = x0 + ix * step
                for iz = 0, samples - 1 do
                        local sz = z0 + iz * step
                        local h = SDF.surfaceHeight(sx, sz, baseY)
                        if h < minH then
                                minH = h
                        end
                        if h > maxH then
                                maxH = h
                        end
                end
        end
        return minH, maxH
end

return SDF
