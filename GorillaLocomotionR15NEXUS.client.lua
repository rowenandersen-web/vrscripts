--[[
	GORILLA TAG STYLE LOCOMOTION  -  one LocalScript, R15, VR, built to run with
	Nexus VR Character Model

	WHAT DOES WHAT
		Nexus VR Character Model (not this script)
			* the camera, the body following your head, the head and arms (IK on the
			  R15 avatar) and showing all of that to every other player
		This script
			* the Gorilla Tag part: your hands are spheres that can't go through parts,
			  they plant on surfaces, your body is pushed / pulled around by them, and
			  you are launched when you let go

	SETUP
		1. Add Nexus VR Character Model to your game (its loader goes in ServerScriptService).
		   In that loader, hand the movement over to this script:
		       Movement = {
		           EnabledMovementMethods = { "None" },
		           DefaultMovementMethod = "None",
		           ...
		       },
		   ("None" turns Nexus' thumbstick walking / teleporting off but keeps the character
		   following your headset. This script also asks Nexus for "None" when it starts.)
		2. Players use R15 avatars (Game Settings > Avatar > R15, the default).
		3. Put this LocalScript in StarterPlayer > StarterPlayerScripts.

	Because Nexus runs for every player and shows each VR player's arms to everyone, this
	stays a LocalScript: nothing here needs the server.

	CONTROLS (VR only)
		Move your hands ............ your hands are the spheres, no buttons needed
		Push / land on a surface ... the hand plants and your body moves instead
		Lift the hand away ......... you let go and are launched by your arm speed

	HOW THE HANDS WORK (same idea as the Unity "Gorilla Locomotion" scripts)
		* Each hand is a sphere (radius = HandSize / 2). Every frame it is SWEPT from where
		  it was to where your real hand is, so it can't pass through a part, however fast
		  you swing.
		* When a hand is pushed into a surface it PLANTS: the hand stays on the surface and
		  your body is moved instead. That is what lets you stand on your hands, pull
		  yourself up ledges and wall climb.
		* When you lift the hand off, you are launched with your recent arm speed.
		* Resting a hand against something without pressing does nothing.

	This script does not touch the camera, your arms or your head, so Nexus stays in charge
	of them. Only you see the transparent hand spheres.

	Tweak the numbers in CONFIG to change the feel.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local player = Players.LocalPlayer

local CONFIG = {
	-- Hands (the collider is always a sphere with radius HandSize.X / 2)
	HandSize = Vector3.new(1, 1, 1),
	HandShape = Enum.PartType.Ball, -- Enum.PartType.Block draws a cube, collision stays a sphere
	HandTransparency = 0.5,
	HandColor = Color3.fromRGB(0, 170, 255),
	HandPlantedColor = Color3.fromRGB(85, 255, 127), -- colour while a hand is planted on something
	HandSkin = 0.02, -- gap kept between the hand and the surface it rests on

	-- Gripping surfaces
	PlantSpeed = 1.5, -- studs/second a hand must hit a surface with to plant
	PlantDepth = 0.2, -- ...or pressing this far into it plants as well
	ReleaseDistance = 0.03, -- lifting the hand this far off the surface lets go
	SurfaceGrip = 1, -- 1 = planted hands never slide (climb / hold), 0 = fully slippery
	GripDeadzone = 1.5, -- studs/second of sideways hand drift that is ignored (stops arm sag climbing)

	-- Your body
	HideTorso = true, -- your own torso is invisible so it never blocks your view

	-- VR
	VRArmScale = 1, -- 1 = the sphere is exactly on your real hand (matches the Nexus arms)

	-- Locomotion
	LaunchMultiplier = 1.1, -- how much of your arm speed you keep when you let go
	LaunchHistoryFrames = 5, -- arm speed is averaged over this many frames before letting go
	PlantMaxSpeed = 120, -- studs/second, safety limit while a hand is planted
	MaxSpeed = 40, -- studs/second, limit for launches and flying
	GravityScale = 0.3, -- 1 = normal Roblox gravity, lower = floatier
	AirDrag = 0.15, -- horizontal slow-down per second while flying
	BodyFriction = 0.8,
}

local HAND_CONTROLS = {
	{ name = "Left", userCFrame = Enum.UserCFrame.LeftHand },
	{ name = "Right", userCFrame = Enum.UserCFrame.RightHand },
}

local BIND_NAME = "GorillaTagLocomotionR15"

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------

-- Heading (yaw) of a look vector, or nil if it points almost straight up/down.
local function lookYaw(look)
	if look.X * look.X + look.Z * look.Z < 0.04 then
		return nil
	end
	return math.atan2(-look.X, -look.Z)
end

local function createHandPart(parent, name)
	local hand = Instance.new("Part")
	hand.Name = name
	hand.Shape = CONFIG.HandShape
	hand.Size = CONFIG.HandSize
	hand.Color = CONFIG.HandColor
	hand.Material = Enum.Material.SmoothPlastic
	hand.Transparency = 1 -- shown once VR is active
	hand.Anchored = true -- positioned by the script every frame
	hand.CanCollide = false
	hand.CanTouch = false
	hand.CanQuery = false
	hand.CastShadow = false
	hand.Parent = parent
	return hand
end

----------------------------------------------------------------------
-- Nexus VR Character Model hookup
----------------------------------------------------------------------

local nexusController = nil -- Nexus' Controller API once it is loaded
local nexusRecentered = false -- set when Nexus moves the play space (recenter / eye level)

task.spawn(function()
	local nexusModule = ReplicatedStorage:WaitForChild("NexusVRCharacterModel", 30)
	if not nexusModule then
		if VRService.VREnabled then
			warn(
				"[GorillaLocomotion] Nexus VR Character Model was not found in ReplicatedStorage. "
					.. "Add its loader to ServerScriptService so your arms are visible to everyone."
			)
		end
		return
	end

	local ok, nexus = pcall(require, nexusModule)
	if not ok or typeof(nexus) ~= "table" or not nexus.Api then
		warn("[GorillaLocomotion] Couldn't load Nexus VR Character Model:", nexus)
		return
	end

	pcall(function()
		nexus.Api:OnRegistered("Controller", function(controller)
			nexusController = controller
			controller:SetActiveController("None") -- this script does the moving
		end)
		nexus.Api:OnRegistered("Input", function(input)
			input.Recentered:Connect(function()
				nexusRecentered = true
			end)
			input.EyeLevelSet:Connect(function()
				nexusRecentered = true
			end)
		end)
	end)
end)

----------------------------------------------------------------------
-- Character setup
----------------------------------------------------------------------

local activeCleanup = nil

local function setupCharacter(character)
	if activeCleanup then
		activeCleanup()
	end

	local humanoid = character:WaitForChild("Humanoid")
	if humanoid.RigType ~= Enum.HumanoidRigType.R15 then
		warn("[GorillaLocomotion] This version needs an R15 character (Game Settings > Avatar > R15).")
		return
	end

	local hrp = character:WaitForChild("HumanoidRootPart")
	local upperTorso = character:WaitForChild("UpperTorso")
	local lowerTorso = character:WaitForChild("LowerTorso")
	local head = character:WaitForChild("Head")

	local connections = {}

	-- The hand spheres live in a local folder, they are never part of your body
	local handFolder = Instance.new("Folder")
	handFolder.Name = "GorillaHands_" .. player.UserId
	handFolder.Parent = Workspace

	local limbs = {}
	for _, control in HAND_CONTROLS do
		table.insert(limbs, {
			userCFrame = control.userCFrame,
			sphere = createHandPart(handFolder, control.name .. "Hand"),
			-- hand resolution state
			handPos = nil, -- where the hand sphere really is (world)
			stuckTime = 0, -- how long the hand has been held back far from your real hand
			prevController = nil, -- where the real hand was last frame (world)
			planted = false,
			plantNormal = Vector3.yAxis,
			adjust = nil, -- how far this hand wants the body moved this frame
		})
	end

	-- Cancels part of Roblox's gravity so jumps feel like Gorilla Tag
	local attachment = Instance.new("Attachment")
	attachment.Name = "GorillaAttachment"
	attachment.Parent = hrp

	local antiGravity = Instance.new("VectorForce")
	antiGravity.Attachment0 = attachment
	antiGravity.RelativeTo = Enum.ActuatorRelativeTo.World
	antiGravity.ApplyAtCenterOfMass = true
	antiGravity.Force = Vector3.zero
	antiGravity.Parent = hrp

	-- Elasticity weight 100 makes the body completely non-bouncy, whatever the floor is made of
	local bodyProps = PhysicalProperties.new(0.7, CONFIG.BodyFriction, 0, 10, 100)
	for _, part in { hrp, lowerTorso, upperTorso, head } do
		part.CustomPhysicalProperties = bodyProps
	end

	-- Queries that ignore your own character, the hand spheres and the camera (Nexus puts its UI there)
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude
	rayParams.RespectCanCollide = true
	local filterCamera = nil

	local handRadius = CONFIG.HandSize.X / 2

	-- Slides the hand sphere from `from` toward `to` and stops it at the first surface.
	-- Returns (new position, surface normal or nil if nothing was in the way).
	local function sweepHand(from, to)
		local disp = to - from
		local dist = disp.Magnitude
		if dist < 1e-4 then
			return from, nil
		end
		local dir = disp / dist
		local result = Workspace:Spherecast(from, handRadius, disp, rayParams)
		if not result then
			return to, nil
		end
		-- Two estimates of how far the sphere could travel; the shorter one is always safe
		local byDistance = math.max(result.Distance - CONFIG.HandSkin, 0)
		local centre = result.Position + result.Normal * (handRadius + CONFIG.HandSkin)
		local byContact = math.clamp((centre - from):Dot(dir), 0, dist)
		return from + dir * math.min(byDistance, byContact, dist), result.Normal
	end

	-- Like sweepHand, but slides along whatever it bumps into (up to 3 bumps), so the hand
	-- glides over curved surfaces, spheres and meshes instead of getting stuck on them.
	-- Returns (new position, normal of the FIRST surface it hit, or nil).
	local function slideHand(from, to)
		local pos = from
		local firstNormal = nil
		for _ = 1, 3 do
			local newPos, normal = sweepHand(pos, to)
			pos = newPos
			if not normal then
				break
			end
			firstNormal = firstNormal or normal
			local rest = to - pos
			local slid = rest - normal * rest:Dot(normal)
			if slid.Magnitude < 1e-3 then
				break
			end
			to = pos + slid
		end
		return pos, firstNormal
	end

	-- Moves one hand toward where the real hand is, without ever entering a part.
	-- Pressing into a surface plants the hand; limb.adjust is then how far the body must move
	-- so that the real hand ends up where the planted hand is.
	local function resolveHand(limb, controller, reset, carry, dt)
		limb.adjust = nil
		local previous = limb.prevController or controller
		limb.prevController = controller

		-- (Re)start: the hand simply sits on the real hand. A huge jump means the play space was
		-- moved (recenter, teleport), so the hand follows instead of being dragged through the map.
		if reset or limb.handPos == nil or (controller - limb.handPos).Magnitude > 12 then
			limb.planted = false
			limb.handPos = controller
			limb.stuckTime = 0
			return
		end

		local controllerDelta = controller - previous
		local justPlanted = false

		if not limb.planted then
			-- Free hand: glide toward the real hand, sliding over anything in the way
			local pos, normal = slideHand(limb.handPos, controller)
			limb.handPos = pos
			if normal then
				local into = -controllerDelta:Dot(normal) / dt
				local depth = (pos - controller):Dot(normal)
				if into >= CONFIG.PlantSpeed or depth >= CONFIG.PlantDepth then
					limb.planted = true
					limb.plantNormal = normal
					justPlanted = true
				end
			end
		elseif carry.Magnitude > 1e-4 then
			-- You walked around your room: the hand comes along instead of dragging you back
			limb.handPos = slideHand(limb.handPos, limb.handPos + carry)
		end

		if limb.planted then
			local normal = limb.plantNormal
			local probe = Workspace:Spherecast(limb.handPos, handRadius * 0.9, -normal * 0.6, rayParams)
			if probe then
				normal = probe.Normal
				limb.plantNormal = normal
			else
				limb.planted = false -- nothing left to hold on to
			end

			local d = controller - limb.handPos
			local dn = d:Dot(normal)
			if limb.planted and dn > CONFIG.ReleaseDistance and not justPlanted then
				limb.planted = false -- the hand was lifted off
			end

			if limb.planted then
				local sideways = d - normal * dn
				local adjust = Vector3.zero
				if dn < 0 then
					adjust = -normal * dn -- push the body out of the surface
				end

				local slide = sideways
				if sideways.Magnitude / dt > CONFIG.GripDeadzone then
					adjust -= sideways * CONFIG.SurfaceGrip -- pull the body instead of sliding the hand
					slide = sideways * (1 - CONFIG.SurfaceGrip)
				end
				if slide.Magnitude > 1e-4 then
					limb.handPos = slideHand(limb.handPos, limb.handPos + slide)
				end
				limb.adjust = adjust
			else
				limb.handPos = slideHand(limb.handPos, controller)
			end
		end

		-- Watchdog: a free hand never stays held back far from your real hand for long,
		-- so an odd shape can never make a hand uncontrollable
		if not limb.planted and (controller - limb.handPos).Magnitude > 1 then
			limb.stuckTime += dt
			if limb.stuckTime > 0.3 then
				limb.handPos = controller
				limb.stuckTime = 0
			end
		else
			limb.stuckTime = 0
		end
	end

	-- Locomotion state
	local launchHistory = {}
	local wasPlanted = false

	-- VR state
	local wasVr = false
	local prevHeadPlay = nil
	local prevOriginYaw = nil
	local controllerTimer = 0

	----------------------------------------------------------------------
	-- Per frame (runs last, after Nexus has moved the camera and the character)
	----------------------------------------------------------------------
	local function update(dt)
		dt = math.clamp(dt, 1 / 240, 1 / 20)
		local camera = Workspace.CurrentCamera
		local vr = VRService.VREnabled and camera ~= nil

		if not vr then
			-- Not in VR: nothing to do (spheres hidden, gravity untouched)
			if wasVr then
				wasVr = false
				for _, limb in limbs do
					limb.sphere.Transparency = 1
					limb.planted = false
					limb.handPos = nil
				end
				table.clear(launchHistory)
				wasPlanted = false
				prevHeadPlay = nil
				antiGravity.Force = Vector3.zero
			end
			return
		end

		local resetNow = not wasVr or nexusRecentered
		nexusRecentered = false
		if not wasVr then
			wasVr = true
			for _, limb in limbs do
				limb.sphere.Transparency = CONFIG.HandTransparency
			end
		end

		-- Nexus must stay on "None" so it doesn't also move the character (the menu can change it)
		controllerTimer += dt
		if nexusController and controllerTimer > 2 then
			controllerTimer = 0
			pcall(function()
				if nexusController:GetActiveController() ~= "None" then
					nexusController:SetActiveController("None")
				end
			end)
		end

		if camera ~= filterCamera then
			filterCamera = camera
			rayParams.FilterDescendantsInstances = { character, handFolder, camera }
		end

		-- Where the VR play space is in the world. With HeadLocked (Roblox default, what Nexus
		-- uses) Camera.CFrame is the play space origin; otherwise it is the head itself.
		local headScale = camera.HeadScale
		local headTracked = VRService:GetUserCFrame(Enum.UserCFrame.Head)
		local headPlay = headTracked.Position * headScale
		local originCF = camera.CFrame
		if not camera.HeadLocked then
			originCF = camera.CFrame * (CFrame.new(headPlay) * headTracked.Rotation):Inverse()
		end

		-- If the play space got turned (snap turn, recenter), hands are put back on your real hands
		local originYaw = lookYaw(originCF.LookVector)
		if originYaw and prevOriginYaw then
			local change = math.atan2(math.sin(originYaw - prevOriginYaw), math.cos(originYaw - prevOriginYaw))
			if math.abs(change) > 0.03 then
				resetNow = true
			end
		end
		prevOriginYaw = originYaw

		-- How far YOU walked around your room this frame (separate from the character moving)
		local carry = Vector3.zero
		if prevHeadPlay and not resetNow then
			carry = originCF:VectorToWorldSpace(headPlay - prevHeadPlay)
		end
		prevHeadPlay = headPlay

		antiGravity.Force = Vector3.new(0, hrp.AssemblyMass * Workspace.Gravity * (1 - CONFIG.GravityScale), 0)

		local plantedCount = 0
		local adjustSum = Vector3.zero

		for _, limb in limbs do
			-- Where your real hand is (world space) and which way it points
			local tracked = VRService:GetUserCFrame(limb.userCFrame)
			local handPlay = tracked.Position * headScale
			local display = headPlay + (handPlay - headPlay) * CONFIG.VRArmScale
			local controller = originCF:PointToWorldSpace(display)
			local orientation = originCF.Rotation * tracked.Rotation

			-- The hand sphere: sweeps toward your real hand, plants on surfaces
			resolveHand(limb, controller, resetNow, carry, dt)
			if limb.planted and limb.adjust then
				plantedCount += 1
				adjustSum += limb.adjust
			end

			limb.sphere.CFrame = CFrame.new(limb.handPos) * orientation
			limb.sphere.Color = limb.planted and CONFIG.HandPlantedColor or CONFIG.HandColor
		end

		-- Locomotion
		local velocity = hrp.AssemblyLinearVelocity
		if plantedCount > 0 then
			-- A planted hand holds the world still, so the body is the one that moves
			velocity = adjustSum / plantedCount / dt
			if velocity.Magnitude > CONFIG.PlantMaxSpeed then
				velocity = velocity.Unit * CONFIG.PlantMaxSpeed
			end
			table.insert(launchHistory, velocity)
			while #launchHistory > CONFIG.LaunchHistoryFrames do
				table.remove(launchHistory, 1)
			end
			wasPlanted = true
			hrp.AssemblyLinearVelocity = velocity
		else
			local changed = false
			if wasPlanted then
				-- Let go: keep the speed your arms had just before
				local sum = Vector3.zero
				for _, v in launchHistory do
					sum += v
				end
				if #launchHistory > 0 then
					velocity = sum / #launchHistory * CONFIG.LaunchMultiplier
				end
				table.clear(launchHistory)
				wasPlanted = false
				changed = true
			end

			if humanoid.FloorMaterial == Enum.Material.Air then
				-- Flying: a little air drag and a speed limit
				local drag = math.exp(-CONFIG.AirDrag * dt)
				velocity = Vector3.new(velocity.X * drag, velocity.Y, velocity.Z * drag)
				changed = true
			end
			if velocity.Magnitude > CONFIG.MaxSpeed then
				velocity = velocity.Unit * CONFIG.MaxSpeed
				changed = true
			end
			if changed then
				hrp.AssemblyLinearVelocity = velocity
			end
		end

		-- Hide your own torso (Nexus handles the head and arms)
		if CONFIG.HideTorso then
			upperTorso.LocalTransparencyModifier = 1
			lowerTorso.LocalTransparencyModifier = 1
		end
	end

	----------------------------------------------------------------------
	-- Cleanup (death / respawn)
	----------------------------------------------------------------------
	local cleaned = false
	local function cleanup()
		if cleaned then
			return
		end
		cleaned = true

		RunService:UnbindFromRenderStep(BIND_NAME)
		for _, connection in connections do
			connection:Disconnect()
		end
		handFolder:Destroy()
		antiGravity:Destroy()
		attachment:Destroy()

		if activeCleanup == cleanup then
			activeCleanup = nil
		end
	end
	activeCleanup = cleanup

	table.insert(connections, humanoid.Died:Connect(cleanup))
	table.insert(
		connections,
		character.AncestryChanged:Connect(function(_, parent)
			if not parent then
				cleanup()
			end
		end)
	)

	-- Last in the frame, so Nexus' camera and character are already updated
	RunService:BindToRenderStep(BIND_NAME, Enum.RenderPriority.Last.Value, update)
end

player.CharacterAdded:Connect(setupCharacter)
if player.Character then
	task.spawn(setupCharacter, player.Character)
end
