-- TerrainClient.lua  (CLIENT)
-- - Sets up matte/flat lighting (kills shine)
-- - Streams Dual Contouring chunks using ChunkManager + LOD (+ MeshPool is auto-inited in Worker)

local Players            = game:GetService("Players")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local RunService         = game:GetService("RunService")
local Lighting           = game:GetService("Lighting")

--------------------------------------------------------------------------------
-- Lighting: choose how matte you want things
--------------------------------------------------------------------------------
-- "flat"  = super flat (no specular, no diffuse, no shadows)
-- "matte" = no specular, a tiny bit of diffuse so shapes still read
local LIGHTING_MODE = "flat"  -- "flat" or "matte"

local function setupLighting(mode)
	-- turn off post effects that add sheen
	for _,e in ipairs(Lighting:GetChildren()) do
		if e:IsA("BloomEffect") or e:IsA("SunRaysEffect") then
			e.Enabled = false
		end
	end

	if mode == "flat" then
		Lighting.EnvironmentSpecularScale = 0
		Lighting.EnvironmentDiffuseScale  = 0
		Lighting.GlobalShadows            = false
		Lighting.Brightness               = 1
		Lighting.Ambient                  = Color3.fromRGB(185,190,185)
		pcall(function() Lighting.OutdoorAmbient = Lighting.Ambient end)
	else -- matte
		Lighting.EnvironmentSpecularScale = 0
		Lighting.EnvironmentDiffuseScale  = 0.12
		Lighting.GlobalShadows            = true
		Lighting.Brightness               = 1
		Lighting.Ambient                  = Color3.fromRGB(170,175,170)
		pcall(function() Lighting.OutdoorAmbient = Lighting.Ambient end)
	end
end

setupLighting(LIGHTING_MODE)

--------------------------------------------------------------------------------
-- DC streaming settings
--------------------------------------------------------------------------------
local SETTINGS = {
        VoxelSize     = 4,     -- studs per voxel (base)
        CellsPerAxis  = 64,    -- chunk width/length in cells (base)
        YCells        = 48,    -- chunk height in cells (supports stacked mountains)

        -- Visible square (render distance) in rings.  With a large render radius,
        -- many chunks will be streamed.  Setting this to 9 provides a 19x19
        -- grid of chunks around the player.  Combine with larger LOD bands to
        -- reduce detail as distance increases.
        RenderRadius  = 9,

        -- Also used to pre-UPGRADE adjacent chunks to highest LOD before stepping in.
        PreloadEdge   = 50,
        -- Max number of worker Actors.  Increase this to allow more concurrent
        -- Dual Contouring jobs when rendering a larger radius.  Be mindful of
        -- memory limits; each worker holds geometry for its current job.
        MaxWorkers    = 18,

        -- How frequently to update the streaming logic (seconds).  Lower this
        -- value to dispatch new chunk jobs more often, which can help when
        -- increasing MaxWorkers or RenderRadius.  Values below ~0.10 may
        -- introduce overhead; adjust as needed.
        UpdateInterval = 0.14,

        -- Vertical streaming configuration.  Mountains rise several stacked
        -- chunks, so bias the range upward while leaving a bit of depth for
        -- caves/valleys beneath the player.  VerticalMargin extends the sampled
        -- height bounds (studs) to ensure meshes overlap cleanly.
        VerticalSpan = { Min = -2, Max = 6 },
        VerticalMargin = 120,
        BaseSurfaceOffset = 3.0, -- voxels; shared with Worker/SDF for consistent sea level
        HeightCacheDuration = 2.0,

        -- LOD bands (Chebyshev ring distance).  For large render distances we
        -- progressively decrease the resolution of far chunks to keep generation
        -- time and memory manageable.  Each band specifies the maximum ring
        -- distance and the voxel factor (CellsPerAxis / factor).  For example,
        -- factor 3 produces ~21k cells; factor 12 produces ~3.4k cells.
        LODBands = {
                { maxDist = 1,  factor = 3  }, -- ring 0-1: very high detail
                { maxDist = 3,  factor = 5  }, -- rings 2-3
                { maxDist = 6,  factor = 8  }, -- rings 4-6
                { maxDist = 9,  factor = 12 }, -- rings 7-9
                { maxDist = math.huge, factor = 16 }, -- beyond: very coarse
        },
}

-- Actor template must exist: ReplicatedStorage.MesherActorTemplate (Actor)
local actorTemplate = ReplicatedStorage:FindFirstChild("MesherActorTemplate")
assert(actorTemplate and actorTemplate:IsA("Actor"),
	"Missing ReplicatedStorage.MesherActorTemplate (Actor)")

-- Modules
local ChunkManager = require(ReplicatedStorage.Modules.ChunkManager)
-- NOTE: We no longer init MeshPool here; Worker auto-inits inside its VM.

-- Create manager
local mgr = ChunkManager.new(actorTemplate, SETTINGS)

--------------------------------------------------------------------------------
-- Camera and control setup
--------------------------------------------------------------------------------
-- Camera and control setup
-- (The default camera settings are used.  If you wish to lock the camera to
-- first-person, you can set `player.CameraMode = Enum.CameraMode.LockFirstPerson`
-- in a separate local script.)

--------------------------------------------------------------------------------
-- Player focus position (HRP)
--------------------------------------------------------------------------------
local function focusPos()
	local plr = Players.LocalPlayer
	if not plr then return Vector3.zero end
	local char = plr.Character
	if not char then return Vector3.zero end
	local hrp = char:FindFirstChild("HumanoidRootPart")
	return hrp and hrp.Position or Vector3.zero
end

--------------------------------------------------------------------------------
-- Kick off initial stream and keep it updated
--------------------------------------------------------------------------------
-- Do an immediate prime so you don't see a blank frame
task.defer(function()
	mgr:updateAround(focusPos())
end)

-- Stream as you walk; small cadence so preloading feels snappy
local acc = 0
RunService.RenderStepped:Connect(function(dt)
	acc += dt
	local interval = SETTINGS.UpdateInterval or 0.15
	if acc > interval then
		acc = 0
		mgr:updateAround(focusPos())
	end
end)

print(string.format(
	"[TerrainClient] DC streaming + LOD ? BaseVox=%d Cells=%d Y=%d Radius=%d Preload=%d (Lighting=%s)",
	SETTINGS.VoxelSize, SETTINGS.CellsPerAxis, SETTINGS.YCells, SETTINGS.RenderRadius,
	SETTINGS.PreloadEdge, LIGHTING_MODE
	))
