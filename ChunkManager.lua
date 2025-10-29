-- ChunkManager.lua ? DC streaming with LOD, vertical stacking, edge preloading, manager-VM pool ops
-- All mesh pool mutations happen inside MesherManagerActor ("commitChunk"/"unloadChunk").
-- Exposes :updateAround(...) (TerrainClient calls this) and uses :step(centerPos) internally.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local SDF = require(ReplicatedStorage.Modules.SDF)

local ChunkManager = {}
ChunkManager.__index = ChunkManager

export type Settings = {
        VoxelSize: number,        -- base voxel size (studs)
        CellsPerAxis: number,     -- base XZ cells per chunk (e.g., 64)
        YCells: number,           -- vertical thickness (cells)
        RenderRadius: number,     -- chunk rings around camera (0 = only current)
        PreloadEdge: number?,     -- studs from chunk edge to pre-upgrade neighbors
        MaxWorkers: number,       -- number of worker Actors
        LODBands: { {maxDist: number, factor: number} }?, -- from near to far
        VerticalRadius: number?,  -- symmetric vertical band count (if VerticalSpan absent)
        VerticalSpan: { Min: number?, Max: number? }?, -- explicit relative vertical range (in chunks)
        VerticalMargin: number?,  -- studs to extend estimated height bounds vertically
        BaseSurfaceOffset: number?, -- base surface offset in voxels (shared with Worker)
        HeightCacheDuration: number?, -- seconds to keep height bounds cached per column
}

-- ========== Manager Actor bridge ==========
local function getManagerActor()
	local plr = Players.LocalPlayer
	if not plr then return nil end
	local ps = plr:FindFirstChildOfClass("PlayerScripts")
	return ps and ps:FindFirstChild("MesherManagerActor")
end

local function requestUnloadOnManager(key: string)
	local mgrActor = getManagerActor()
	if mgrActor then
		mgrActor:SendMessage("unloadChunk", { Key = key })
	end
end

-- ========== Utilities ==========
local function keyFor(cx, cy, cz)
	return string.format("%d:%d:%d", cx, cy, cz)
end

local function ringIter(r: number)
	local function line(ax, az, bx, bz, acc)
		local dx, dz = bx - ax, bz - az
		local n = math.max(math.abs(dx), math.abs(dz))
		if n <= 0 then return end
		for i = 0, n do
			local t = i / n
			acc[#acc+1] = { math.floor(ax + t * dx + 0.5), math.floor(az + t * dz + 0.5) }
		end
	end
	local acc = {}
	if r == 0 then
		acc[1] = {0,0}; return acc
	end
	line(-r, -r,  r, -r, acc)
	line( r, -r,  r,  r, acc)
	line( r,  r, -r,  r, acc)
	line(-r,  r, -r, -r, acc)
	return acc
end

local function cloneActor(actorTemplate: Instance)
	local plr = Players.LocalPlayer
	local ps = plr and plr:FindFirstChildOfClass("PlayerScripts")
	local a = actorTemplate:Clone()
	a.Name = "MesherActor_" .. tostring(math.random(1000000, 9999999))
	if ps then a.Parent = ps else a.Parent = actorTemplate.Parent end
	return a
end

local function dimsFor(factor: number, baseCells: number, baseY: number): Vector3int16
	return Vector3int16.new(
		math.max(2, math.floor(baseCells / factor + 0.5)),
		math.max(2, math.floor(baseY    / factor + 0.5)),
		math.max(2, math.floor(baseCells / factor + 0.5))
	)
end

-- LOD metric chooser: treat bands as ring counts if they're small (<= RenderRadius+0.5),
-- else treat them as stud distances.
local function chooseLODFactorSmart(bands, ringDist: number, studsDist: number, settings): (number, number)
	local useRings = false
	if bands and #bands > 0 then
		local th = bands[1].maxDist
		if type(th) == "number" and th <= (settings.RenderRadius + 0.5) then
			useRings = true
		end
	end
	local metric = useRings and ringDist or studsDist
	for i = 1, #bands do
		if metric <= bands[i].maxDist then
			return bands[i].factor, i-1 -- lodIdx = i-1
		end
	end
	return bands[#bands].factor, #bands-1
end

-- ========== Constructor ==========
function ChunkManager.new(actorTemplate: Instance, settings: Settings)
	local self = setmetatable({}, ChunkManager)
        self.settings      = settings
        self.actorTemplate = actorTemplate

        self.activeChunks  = {}   -- key -> marker BoolValue
        self.pending       = {}   -- key -> worker record
        self.workers       = {}   -- { {Actor=Actor, Busy=bool}, ... }
        self.freeWorkers   = {}   -- stack of available worker records
        self.chunkLOD      = {}   -- key -> current lodIdx
        self.pendingLOD    = {}   -- key -> lodIdx being computed

        self.baseSurfaceOffset = settings.BaseSurfaceOffset or 2.0
        self.groundOffsetStuds = self.baseSurfaceOffset * settings.VoxelSize
        self.verticalBoundsCache = {} -- "cx:cz" -> {Min, Max, Expire}
        self.heightCacheDuration = settings.HeightCacheDuration or 1.25

	-- Job queue: holds chunk requests that could not be dispatched due to lack
	-- of available workers.  The key maps to a job table containing chunk
	-- coordinates and LOD information.  Queued jobs are dispatched in FIFO
	-- order once workers become free.
	self.jobQueue = {}

	-- marker folder
	self.chunkFolder = workspace:FindFirstChild("ClientChunks")
	if not self.chunkFolder then
		local f = Instance.new("Folder")
		f.Name = "ClientChunks"; f.Parent = workspace
		self.chunkFolder = f
	end

	-- workers
	for _ = 1, settings.MaxWorkers do
		local a = cloneActor(actorTemplate)
		local rec = { Actor = a, Busy = false }
		table.insert(self.workers, rec)
		table.insert(self.freeWorkers, rec)
	end

	return self
end

-- ========== Dispatch ==========
function ChunkManager:dispatch(cx: number, cy: number, cz: number, lodIdx: number, factor: number, origin: Vector3, dims: Vector3int16)
        local key = keyFor(cx, cy, cz)
        -- If no free workers, queue the job for later dispatch.  Overwrite any
        -- existing queued job for the same key so that only the latest LOD
        -- request is kept.  Mark the lod as pending to avoid requeueing.
        if #self.freeWorkers <= 0 then
                self.jobQueue[key] = {
                        cx    = cx,
                        cy    = cy,
                        cz    = cz,
                        lodIdx= lodIdx,
                        factor= factor,
                        origin= origin,
                        dims  = dims,
		}
		self.pendingLOD[key] = lodIdx
		return
	end
	local worker = table.remove(self.freeWorkers, #self.freeWorkers)
	worker.Busy = true

        worker.Actor:SendMessage("generateMesh", {
                Key = key,
                Origin = origin,
                VoxelSize = self.settings.VoxelSize * factor,
                BaseVoxelSize = self.settings.VoxelSize,
                Dims = dims,
                LODLevel = lodIdx,
                ChunkIndexY = cy,
                BaseSurfaceOffset = self.baseSurfaceOffset,
        })
        self.pending[key] = worker
        self.pendingLOD[key] = lodIdx
end

-- ========== Main step (expects 3D world center) ==========
function ChunkManager:step(centerPos: Vector3)
        local s        = self.settings
        local baseVox  = s.VoxelSize
        local baseY    = s.YCells
        local baseN    = s.CellsPerAxis
        local radius   = s.RenderRadius
        local preload  = s.PreloadEdge or 0

        local bands = s.LODBands or {
                { maxDist = radius * baseN * baseVox * 0.45, factor = 2 },
                { maxDist = radius * baseN * baseVox * 0.85, factor = 4 },
                { maxDist = math.huge,                        factor = 8 },
        }

        local chunkSize   = baseVox * baseN
        local chunkHeight = baseVox * baseY
        local wx = math.floor(centerPos.X / chunkSize)
        local wz = math.floor(centerPos.Z / chunkSize)
        local wy = math.floor(centerPos.Y / chunkHeight)
        local lx = centerPos.X - wx * chunkSize
        local lz = centerPos.Z - wz * chunkSize

        local span = s.VerticalSpan
        local spanMin = span and math.floor(span.Min or 0) or -math.floor(s.VerticalRadius or 0)
        local spanMax = span and math.floor(span.Max or 0) or math.floor(s.VerticalRadius or 0)
        if spanMin > spanMax then spanMin, spanMax = spanMax, spanMin end

        local verticalMargin = s.VerticalMargin or (chunkHeight * 0.35)
        local heightCacheDuration = self.heightCacheDuration
        local columnCache = self.verticalBoundsCache
        local baseOffset = self.groundOffsetStuds
        local seenColumns: {[string]: boolean} = {}
        local canEstimate = typeof(SDF.estimateHeightRange) == "function"

        local wanted: {[string]: boolean} = {}

        local function ensureMarker(key: string, cx: number, cy: number, cz: number)
                local m = self.activeChunks[key]
                if m then
                        pcall(function()
                                m:SetAttribute("cx", cx)
                                m:SetAttribute("cy", cy)
                                m:SetAttribute("cz", cz)
                        end)
                        return m
                end
                local v = Instance.new("BoolValue")
                v.Name = key; v.Value = false
                v:SetAttribute("JobNonce", 0)
                v:SetAttribute("Pending", true)
                pcall(function()
                        v:SetAttribute("cx", cx)
                        v:SetAttribute("cy", cy)
                        v:SetAttribute("cz", cz)
                end)
                v.Parent = self.chunkFolder
                self.activeChunks[key] = v
                return v
        end

        local function verticalRangeForChunk(cx: number, cz: number): (number, number)
                local columnKey = string.format("%d:%d", cx, cz)
                seenColumns[columnKey] = true

                if not canEstimate then
                        local minCy = wy + spanMin
                        local maxCy = wy + spanMax
                        if minCy > maxCy then
                                minCy, maxCy = maxCy, minCy
                        end
                        return minCy, maxCy
                end

                local now = os.clock()
                local cache = columnCache[columnKey]
                if (not cache) or (cache.Expire < now) then
                        local originX = cx * chunkSize
                        local originZ = cz * chunkSize
                        local minH, maxH = SDF.estimateHeightRange(originX, originZ, chunkSize, baseOffset)
                        minH -= verticalMargin
                        maxH += verticalMargin
                        local minCyEst = math.floor(minH / chunkHeight)
                        local maxCyEst = math.floor(maxH / chunkHeight)
                        cache = {
                                Min = minCyEst,
                                Max = maxCyEst,
                                Expire = now + heightCacheDuration,
                        }
                        columnCache[columnKey] = cache
                end

                local minCy = cache.Min
                local maxCy = cache.Max
                local spanMinAbs = wy + spanMin
                local spanMaxAbs = wy + spanMax
                if spanMinAbs <= spanMaxAbs then
                        minCy = math.min(minCy, spanMinAbs)
                        maxCy = math.max(maxCy, spanMaxAbs)
                else
                        minCy = math.min(minCy, spanMaxAbs)
                        maxCy = math.max(maxCy, spanMinAbs)
                end
                if minCy > maxCy then
                        minCy, maxCy = maxCy, minCy
                end
                return minCy, maxCy
        end

        local function eachVertical(minCy: number, maxCy: number, callback)
                if minCy > maxCy then
                        return
                end
                if wy >= minCy and wy <= maxCy then
                        callback(wy)
                        local offset = 1
                        while true do
                                local visited = false
                                local below = wy - offset
                                local above = wy + offset
                                if below >= minCy then
                                        callback(below)
                                        visited = true
                                end
                                if above <= maxCy then
                                        callback(above)
                                        visited = true
                                end
                                if not visited then
                                        break
                                end
                                offset += 1
                        end
                else
                        if wy < minCy then
                                for cy = minCy, maxCy do
                                        callback(cy)
                                end
                        else
                                for cy = maxCy, minCy, -1 do
                                        callback(cy)
                                end
                        end
                end
        end

        local function request(dx: number, dz: number, forcedLodIdx: number?, overrideMinCy: number?, overrideMaxCy: number?)
                local cx, cz = wx + dx, wz + dz
                local columnKey = string.format("%d:%d", cx, cz)
                seenColumns[columnKey] = true
                local minCy, maxCy
                if overrideMinCy ~= nil or overrideMaxCy ~= nil then
                        local minOverride = overrideMinCy or overrideMaxCy or wy
                        local maxOverride = overrideMaxCy or overrideMinCy or wy
                        if minOverride > maxOverride then
                                minCy, maxCy = maxOverride, minOverride
                        else
                                minCy, maxCy = minOverride, maxOverride
                        end
                else
                        minCy, maxCy = verticalRangeForChunk(cx, cz)
                end

                eachVertical(minCy, maxCy, function(cy: number)
                        local ringDist = math.max(math.max(math.abs(dx), math.abs(dz)), math.abs(cy - wy))
                        local chunkCenter = Vector3.new((cx + 0.5) * chunkSize, (cy + 0.5) * chunkHeight, (cz + 0.5) * chunkSize)
                        local studsDist = (chunkCenter - centerPos).Magnitude

                        local factor, lodIdx
                        if forcedLodIdx ~= nil then
                                lodIdx = forcedLodIdx
                                local band = bands[lodIdx + 1]
                                factor = band and band.factor or 1
                        else
                                factor, lodIdx = chooseLODFactorSmart(bands, ringDist, studsDist, s)
                        end

                        local dims   = dimsFor(factor, baseN, baseY)
                        local origin = Vector3.new(cx * chunkSize, cy * chunkHeight, cz * chunkSize)

                        local key = keyFor(cx, cy, cz)
                        wanted[key] = true
                        ensureMarker(key, cx, cy, cz)
                        local currentLOD = self.chunkLOD[key]
                        local isPending  = (self.pending[key] ~= nil) or (self.pendingLOD[key] ~= nil)
                        if (not currentLOD) or (lodIdx ~= currentLOD and not isPending) then
                                self:dispatch(cx, cy, cz, lodIdx, factor, origin, dims)
                        end
                end)
        end

        for r = 0, radius do
                local coords = ringIter(r)
                for _, coord in ipairs(coords) do
                        local dx, dz = coord[1], coord[2]
                        request(dx, dz)
                end
        end

        if preload > 0 then
                local nearLeft   = (lx <= preload)
                local nearRight  = (chunkSize - lx <= preload)
                local nearFront  = (lz <= preload)
                local nearBack   = (chunkSize - lz <= preload)

                local function preloadRequest(dx: number, dz: number)
                        request(dx, dz, 0, wy, wy)
                end

                if nearLeft  then preloadRequest(-1,  0) end
                if nearRight then preloadRequest( 1,  0) end
                if nearFront then preloadRequest( 0, -1) end
                if nearBack  then preloadRequest( 0,  1) end

                if nearLeft   and nearFront then preloadRequest(-1, -1) end
                if nearLeft   and nearBack  then preloadRequest(-1,  1) end
                if nearRight  and nearFront then preloadRequest( 1, -1) end
                if nearRight  and nearBack  then preloadRequest( 1,  1) end
        end

        for columnKey, _ in pairs(columnCache) do
                if not seenColumns[columnKey] then
                        columnCache[columnKey] = nil
                end
        end

        -- finalize any completed jobs (marker.Value is set true by ManagerInbox on commit)
        for k, worker in pairs(self.pending) do
                local marker = self.activeChunks[k]
                if marker and marker.Value == true then
                        self.pending[k] = nil
                        self.chunkLOD[k] = self.pendingLOD[k] or 0
			self.pendingLOD[k] = nil
			worker.Busy = false
			table.insert(self.freeWorkers, worker)
		end
	end
	-- Remove queued jobs for keys that are no longer wanted.  Also remove
	-- pendingLOD for these keys so that future requests can be scheduled.
	for key,_ in pairs(self.jobQueue) do
		if not wanted[key] then
			self.jobQueue[key] = nil
			self.pendingLOD[key] = nil
		end
	end

	-- Dispatch queued jobs while there are free workers and remaining queued jobs.
	-- This ensures that all requested chunks are eventually processed, even if
	-- MaxWorkers limits were exceeded on previous frames.
        for key, job in pairs(self.jobQueue) do
                if #self.freeWorkers <= 0 then
                        break
                end
                -- Remove from queue and dispatch
                self.jobQueue[key] = nil
                self:dispatch(job.cx, job.cy, job.cz, job.lodIdx, job.factor, job.origin, job.dims)
        end

        -- cleanup: anything not wanted gets unloaded by the manager
        for k, marker in pairs(self.activeChunks) do
                if not wanted[k] then
			requestUnloadOnManager(k)
			if marker and marker.Parent then marker:Destroy() end
			self.activeChunks[k] = nil
			self.chunkLOD[k] = nil
			self.pending[k] = nil
			self.pendingLOD[k] = nil
		end
	end
end

-- ========== Back-compat wrapper ==========
function ChunkManager:updateAround(pos)
        local center: Vector3
        if typeof(pos) == "Vector3" then
                center = pos
        elseif typeof(pos) == "Vector2" then
                center = Vector3.new(pos.X, 0, pos.Y)
        else
                local cam = workspace.CurrentCamera
                center = (cam and cam.CFrame.Position) or Vector3.zero
        end
        self:step(center)
end

return ChunkManager
