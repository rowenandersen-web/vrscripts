--[[
	GorillaVR (physics version)  -  one LocalScript

	Put this in:  StarterPlayer > StarterPlayerScripts   (NOT StarterCharacterScripts)
	Delete / disable the old GorillaVR script so only one of them runs.

	How it works
	  * BODY: a real physics ball (plus a small head ball welded on) that falls, slides and
	    collides with the map. Your camera is attached to it.
	  * HANDS: real physics balls. Each one is pulled to its controller by AlignPosition and
	    AlignOrientation constraints, with ReactionForceEnabled on, so when a hand is blocked by
	    the ground or a wall the constraint pushes your BODY the other way. That push is the
	    Gorilla Tag movement.
	  * ARMS: IK arms drawn from your shoulders to the physical hands (they stretch if needed).
	  * CAMERA: Camera.CFrame is the VR tracking-space origin and Roblox adds your real head
	    pose on top (HeadLocked), so the view follows your head. You can walk/lean around your
	    room; if you go past LeanLimit the body is dragged along with you.

	Everything you will want to tweak is in CONFIG just below.
	Open the Output window: the script prints [GorillaVR] messages and any errors it hits.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VRService = game:GetService("VRService")
local HapticService = game:GetService("HapticService")
local StarterGui = game:GetService("StarterGui")

local function log(...)
	print("[GorillaVR]", ...)
end

---------------------------------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------------------------------
local CONFIG = {
	HeadScale = 2,             -- size of the world relative to you
	Gravity = 75,              -- applied to this client's physics only (your old script used 75 too)

	-- Turning (right thumbstick)
	TurnMode = "Snap",         -- "Snap" or "Smooth"
	SnapAngle = 30,            -- degrees per flick
	SmoothTurnSpeed = 150,     -- degrees per second

	-- Physics body (everything below that is a size/distance gets multiplied by HeadScale)
	BodyRadius = 1.0,
	HeadRadius = 0.5,
	HeadHeight = 1.6,          -- head is this far above the body ball's center
	BodyDensity = 3,
	BodyFriction = 0.5,
	MaxSpeed = 25,             -- speed cap (also multiplied by HeadScale)
	LeanLimit = 1.5,           -- how far you can walk/lean in your room before the body follows

	-- Physics hands
	HandRadius = 0.4,
	HandDensity = 8,           -- hand mass vs body mass decides how hard pushes launch you
	HandFriction = 2,          -- high = hands grip surfaces
	HandResponsiveness = 75,   -- stiffness of the AlignPosition (higher = tighter tracking, harder pushes)
	HandMaxAcceleration = 4000,-- caps the force each hand constraint can apply
	MaxHandDistance = 4,       -- if a hand gets stuck this far from its controller it snaps back

	-- Avatar / IK arm look
	UpperArm = 1.25,
	Forearm = 1.25,
	ShoulderHalfWidth = 0.8,
	NeckDrop = 0.9,            -- head to shoulder height
	TorsoHeight = 1.3,
	TorsoWidth = 1.5,
	TorsoDepth = 0.7,
	ArmThickness = 0.35,
	HandOffset = Vector3.new(0, 0, 0), -- shift the hand from the controller position (controller space)
	AvatarColor = Color3.fromRGB(120, 90, 70),
	HandColor = Color3.fromRGB(90, 65, 50),

	ShowColliders = false,     -- true = show the body/head collision balls (good for debugging)
	HideControllerModels = true,
}

---------------------------------------------------------------------------------------------------
-- Wait for VR
---------------------------------------------------------------------------------------------------
if not UserInputService.VREnabled then
	warn("[GorillaVR] VR is not enabled yet, waiting for a headset...")
	while not UserInputService.VREnabled do
		task.wait(0.5)
	end
end
log("VR detected, starting up.")

---------------------------------------------------------------------------------------------------
-- Setup
---------------------------------------------------------------------------------------------------
local player = Players.LocalPlayer
local S = CONFIG.HeadScale

local BODY_R = CONFIG.BodyRadius * S
local HEAD_R = CONFIG.HeadRadius * S
local HEAD_UP = CONFIG.HeadHeight * S
local MAX_SPEED = CONFIG.MaxSpeed * S
local LEAN_LIMIT = CONFIG.LeanLimit * S
local HAND_R = CONFIG.HandRadius * S
local MAX_HAND_DIST = CONFIG.MaxHandDistance * S
local UPPER_LEN = CONFIG.UpperArm * S
local FORE_LEN = CONFIG.Forearm * S
local SHOULDER_W = CONFIG.ShoulderHalfWidth * S
local NECK_DROP = CONFIG.NeckDrop * S
local TORSO_H = CONFIG.TorsoHeight * S
local TORSO_W = CONFIG.TorsoWidth * S
local TORSO_D = CONFIG.TorsoDepth * S
local ARM_T = CONFIG.ArmThickness * S
local HAND_OFFSET = CONFIG.HandOffset * S
local SKIN = 0.02 * S

local avatarFolder = Instance.new("Folder")
avatarFolder.Name = "GorillaVRAvatar"
avatarFolder.Parent = workspace

-- Used for the "drag the body along when you walk in your room" check.
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.RespectCanCollide = true
rayParams.IgnoreWater = true

local function refreshFilter()
	local list = { avatarFolder }
	for _, plr in Players:GetPlayers() do
		if plr.Character then
			table.insert(list, plr.Character)
		end
	end
	rayParams.FilterDescendantsInstances = list
end

local function watchPlayer(plr)
	plr.CharacterAdded:Connect(function()
		task.defer(refreshFilter)
	end)
	plr.CharacterRemoving:Connect(function()
		task.defer(refreshFilter)
	end)
end

for _, plr in Players:GetPlayers() do
	watchPlayer(plr)
end
Players.PlayerAdded:Connect(watchPlayer)
Players.PlayerRemoving:Connect(function()
	task.defer(refreshFilter)
end)
refreshFilter()

if CONFIG.HideControllerModels then
	pcall(function()
		StarterGui:SetCore("VREnableControllerModels", false)
	end)
end

-- The default controls would fight us for the character.
task.spawn(function()
	pcall(function()
		local playerModule = require(player:WaitForChild("PlayerScripts"):WaitForChild("PlayerModule"))
		playerModule:GetControls():Disable()
	end)
end)

---------------------------------------------------------------------------------------------------
-- Haptics
---------------------------------------------------------------------------------------------------
local function buzz(side, strength)
	local motor = side == 1 and Enum.VibrationMotor.RightHand or Enum.VibrationMotor.LeftHand
	local amount = math.clamp(strength, 0.15, 1)
	pcall(HapticService.SetMotor, HapticService, Enum.UserInputType.Gamepad1, motor, amount)
	task.delay(0.06, function()
		pcall(HapticService.SetMotor, HapticService, Enum.UserInputType.Gamepad1, motor, 0)
	end)
end

---------------------------------------------------------------------------------------------------
-- Physics body: body ball + welded head ball, locked upright
---------------------------------------------------------------------------------------------------
local function makeBall(name, radius, density, friction, frictionWeight)
	local p = Instance.new("Part")
	p.Name = name
	p.Shape = Enum.PartType.Ball
	p.Size = Vector3.one * radius * 2
	p.Material = Enum.Material.SmoothPlastic
	p.Anchored = false
	p.CanCollide = true
	p.CanTouch = false
	p.CanQuery = false
	p.CastShadow = false
	p.CustomPhysicalProperties = PhysicalProperties.new(density, friction, 0, frictionWeight, 1)
	return p
end

local colliderTransparency = CONFIG.ShowColliders and 0.6 or 1

local body = makeBall("Body", BODY_R, CONFIG.BodyDensity, CONFIG.BodyFriction, 1)
body.Transparency = colliderTransparency
body.CFrame = CFrame.new(0, 50, 0)
body.Parent = avatarFolder

local headBall = makeBall("HeadCollider", HEAD_R, 0.5, 0.2, 1)
headBall.Transparency = colliderTransparency
headBall.CFrame = body.CFrame * CFrame.new(0, HEAD_UP, 0)
headBall.Parent = avatarFolder

local headWeld = Instance.new("WeldConstraint")
headWeld.Part0 = body
headWeld.Part1 = headBall
headWeld.Parent = body

-- Keep the body upright so it slides instead of rolling.
local lockAtt = Instance.new("Attachment")
lockAtt.Name = "UprightAttachment"
lockAtt.Parent = body
local lockOrientation = Instance.new("AlignOrientation")
lockOrientation.Name = "UprightLock"
lockOrientation.Mode = Enum.OrientationAlignmentMode.OneAttachment
lockOrientation.Attachment0 = lockAtt
lockOrientation.CFrame = CFrame.new()
lockOrientation.RigidityEnabled = true
lockOrientation.Parent = body

local function noCollide(a, b)
	local c = Instance.new("NoCollisionConstraint")
	c.Part0 = a
	c.Part1 = b
	c.Parent = a
end

---------------------------------------------------------------------------------------------------
-- Physics hands: pulled to the controllers with AlignPosition / AlignOrientation constraints
---------------------------------------------------------------------------------------------------
local function makeArm(side, userCFrame)
	local hand = makeBall(side == 1 and "RightHand" or "LeftHand", HAND_R, CONFIG.HandDensity, CONFIG.HandFriction, 100)
	hand.Color = CONFIG.HandColor
	hand.CanTouch = true
	hand.CFrame = body.CFrame
	hand.Parent = avatarFolder

	noCollide(hand, body)
	noCollide(hand, headBall)

	local handAtt = Instance.new("Attachment")
	handAtt.Name = "HandAttachment"
	handAtt.Parent = hand

	-- This attachment lives on the BODY and is moved to the controller every frame.
	-- Because the constraint's other end is on the body, the reaction force pushes the body.
	local targetAtt = Instance.new("Attachment")
	targetAtt.Name = side == 1 and "RightTarget" or "LeftTarget"
	targetAtt.Parent = body

	local align = Instance.new("AlignPosition")
	align.Mode = Enum.PositionAlignmentMode.TwoAttachment
	align.Attachment0 = handAtt
	align.Attachment1 = targetAtt
	align.RigidityEnabled = false
	align.ReactionForceEnabled = true
	align.ApplyAtCenterOfMass = true
	align.MaxForce = hand.Mass * CONFIG.HandMaxAcceleration
	align.MaxVelocity = math.huge
	align.Responsiveness = CONFIG.HandResponsiveness
	align.Parent = hand

	local orient = Instance.new("AlignOrientation")
	orient.Mode = Enum.OrientationAlignmentMode.TwoAttachment
	orient.Attachment0 = handAtt
	orient.Attachment1 = targetAtt
	orient.RigidityEnabled = true
	orient.ReactionTorqueEnabled = false
	orient.Parent = hand

	local arm = {
		side = side,                 -- 1 = right, -1 = left
		userCFrame = userCFrame,
		hand = hand,
		targetAtt = targetAtt,
		needsSnap = true,
		lastBuzz = 0,
	}

	hand.Touched:Connect(function(other)
		if not other.CanCollide or other:IsDescendantOf(avatarFolder) then
			return
		end
		local char = player.Character
		if char and other:IsDescendantOf(char) then
			return
		end
		local now = os.clock()
		if now - arm.lastBuzz > 0.08 then
			arm.lastBuzz = now
			buzz(side, hand.AssemblyLinearVelocity.Magnitude / (MAX_SPEED * 1.5))
		end
	end)

	return arm
end

local rightArm = makeArm(1, Enum.UserCFrame.RightHand)
local leftArm = makeArm(-1, Enum.UserCFrame.LeftHand)
noCollide(rightArm.hand, leftArm.hand)
local arms = { leftArm, rightArm }

---------------------------------------------------------------------------------------------------
-- Visual avatar: torso + IK arms (anchored, no collision)
---------------------------------------------------------------------------------------------------
local function newVisualPart(name, shape, color, size)
	local p = Instance.new("Part")
	p.Name = name
	p.Shape = shape
	p.Size = size
	p.Color = color
	p.Material = Enum.Material.SmoothPlastic
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.Massless = true
	p.CastShadow = false
	p.Parent = avatarFolder
	return p
end

local torso = newVisualPart("Torso", Enum.PartType.Block, CONFIG.AvatarColor, Vector3.new(TORSO_W, TORSO_H, TORSO_D))

for _, arm in arms do
	arm.upper = newVisualPart("UpperArm", Enum.PartType.Block, CONFIG.AvatarColor, Vector3.new(ARM_T, ARM_T, 1))
	arm.fore = newVisualPart("Forearm", Enum.PartType.Block, CONFIG.AvatarColor, Vector3.new(ARM_T, ARM_T, 1))
	arm.shoulderBall = newVisualPart("Shoulder", Enum.PartType.Ball, CONFIG.AvatarColor, Vector3.one * ARM_T * 1.3)
	arm.elbowBall = newVisualPart("Elbow", Enum.PartType.Ball, CONFIG.AvatarColor, Vector3.one * ARM_T * 1.2)
end

local function placeSegment(part, a, b)
	local diff = b - a
	local len = diff.Magnitude
	if len < 1e-4 then
		return
	end
	local up = (math.abs(diff.Y / len) > 0.98) and Vector3.xAxis or Vector3.yAxis
	part.Size = Vector3.new(ARM_T, ARM_T, len)
	part.CFrame = CFrame.lookAt(a, b, up) * CFrame.new(0, 0, -len / 2)
end

-- Two-bone IK in world space. Returns the elbow position. If the hand is farther away than the
-- arm is long, both bones are stretched so the arm still reaches the hand.
local function solveElbow(shoulder, hand, pole)
	local l1, l2 = UPPER_LEN, FORE_LEN
	local toHand = hand - shoulder
	local dist = toHand.Magnitude
	if dist < 1e-3 then
		return shoulder + pole.Unit * l1
	end
	local dir = toHand / dist

	if dist > l1 + l2 then
		local k = dist / (l1 + l2)
		l1, l2 = l1 * k, l2 * k
	end

	local d = math.clamp(dist, math.abs(l1 - l2) + 1e-3, l1 + l2 - 1e-3)
	local a = (l1 * l1 - l2 * l2 + d * d) / (2 * d)
	local h = math.sqrt(math.max(l1 * l1 - a * a, 0))

	local perp = pole - dir * pole:Dot(dir)
	if perp.Magnitude < 1e-3 then
		perp = dir:Cross(Vector3.xAxis)
		if perp.Magnitude < 1e-3 then
			perp = dir:Cross(Vector3.zAxis)
		end
	end
	return shoulder + dir * a + perp.Unit * h
end

---------------------------------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------------------------------
local originCF = CFrame.new()          -- VR tracking-space origin in the world (always upright, yaw only)
local yaw = 0                          -- which way the rig is rotated (snap/smooth turning)
local neutral = Vector3.zero           -- "center of the room" in tracking space (scaled)
local needsCalibrate = true
local bodyYaw = 0
local turnInput = 0
local turnLatched = false
local lastStepClock = os.clock()
local spawnFloor = Vector3.new(0, 0, 0)
local spawnYaw = 0
local started = false

RunService.PostSimulation:Connect(function()
	lastStepClock = os.clock()
end)

local function placeRig(floorPos, facingYaw)
	body.CFrame = CFrame.new(floorPos + Vector3.new(0, BODY_R + 0.5, 0))
	body.AssemblyLinearVelocity = Vector3.zero
	body.AssemblyAngularVelocity = Vector3.zero
	yaw = facingYaw
	bodyYaw = facingYaw
	needsCalibrate = true
	for _, arm in arms do
		arm.needsSnap = true
	end
end

-- Click the left thumbstick to recenter (also useful if you walked to a new spot in your room).
UserInputService.InputBegan:Connect(function(input)
	if input.KeyCode == Enum.KeyCode.ButtonL3 then
		pcall(VRService.RecenterUserHeadCFrame, VRService)
		needsCalibrate = true
	end
end)

---------------------------------------------------------------------------------------------------
-- Turning
---------------------------------------------------------------------------------------------------
UserInputService.InputChanged:Connect(function(input)
	if input.KeyCode == Enum.KeyCode.Thumbstick2 then
		turnInput = input.Position.X
	end
end)

-- Turns the rig but keeps your head where it is in the world (no sideways swing).
local function turnBy(angle, headLocal)
	local oldRot = CFrame.Angles(0, yaw, 0)
	local lean = headLocal - neutral
	yaw += angle
	local newRot = CFrame.Angles(0, yaw, 0)
	neutral = headLocal - newRot:Inverse() * (oldRot * lean)
end

local function handleTurning(headLocal, dt)
	if CONFIG.TurnMode == "Snap" then
		if turnLatched then
			if math.abs(turnInput) < 0.3 then
				turnLatched = false
			end
		elseif math.abs(turnInput) > 0.7 then
			turnLatched = true
			turnBy(-math.sign(turnInput) * math.rad(CONFIG.SnapAngle), headLocal)
		end
	elseif math.abs(turnInput) > 0.15 then
		turnBy(-turnInput * math.rad(CONFIG.SmoothTurnSpeed) * dt, headLocal)
	end
end

---------------------------------------------------------------------------------------------------
-- Character handling (the real character is hidden and just follows your body)
---------------------------------------------------------------------------------------------------
local function hideInstance(inst)
	if inst:IsA("BasePart") then
		inst.LocalTransparencyModifier = 1
	elseif inst:IsA("Decal") then
		inst.Transparency = 1
	end
end

local function spawnPointFromCharacter(char)
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp then
		local look = hrp.CFrame.LookVector
		return hrp.Position - Vector3.new(0, 3, 0), math.atan2(-look.X, -look.Z)
	end
	return nil
end

local function fallbackSpawn()
	local spawnLocation = workspace:FindFirstChildWhichIsA("SpawnLocation", true)
	if spawnLocation then
		local look = spawnLocation.CFrame.LookVector
		return spawnLocation.Position + Vector3.new(0, spawnLocation.Size.Y / 2, 0), math.atan2(-look.X, -look.Z)
	end
	return Vector3.new(0, 5, 0), 0
end

local function onCharacter(char)
	task.defer(refreshFilter)
	local hum = char:WaitForChild("Humanoid", 10)
	local hrp = char:WaitForChild("HumanoidRootPart", 10)
	if not hum or not hrp then
		warn("[GorillaVR] Character has no Humanoid/HumanoidRootPart - keeping the VR rig at the spawn point.")
		return
	end

	hum.PlatformStand = true
	hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
	for _, inst in char:GetDescendants() do
		hideInstance(inst)
	end
	char.DescendantAdded:Connect(hideInstance)

	local floorPos, facing = spawnPointFromCharacter(char)
	if floorPos then
		spawnFloor, spawnYaw = floorPos, facing
		pcall(VRService.RecenterUserHeadCFrame, VRService)
		task.wait(0.2)
		placeRig(spawnFloor, spawnYaw)
		log("Rig placed at your character's spawn.")
	end
end

player.CharacterAdded:Connect(onCharacter)
if player.Character then
	task.spawn(onCharacter, player.Character)
end

-- The humanoid keeps turning collisions back on; keep our pinned character non-colliding.
RunService.Stepped:Connect(function()
	local char = player.Character
	if not char then
		return
	end
	for _, inst in char:GetDescendants() do
		if inst:IsA("BasePart") and inst.CanCollide then
			inst.CanCollide = false
		end
	end
end)

-- Start right away (don't wait for the character), at the spawn point if we can find one.
do
	local floorPos, facing = spawnPointFromCharacter(player.Character)
	if not floorPos then
		floorPos, facing = fallbackSpawn()
	end
	spawnFloor, spawnYaw = floorPos, facing
	pcall(VRService.RecenterUserHeadCFrame, VRService)
	placeRig(spawnFloor, spawnYaw)
end

---------------------------------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------------------------------
local function configureCamera(camera)
	if camera.CameraType ~= Enum.CameraType.Scriptable then
		camera.CameraType = Enum.CameraType.Scriptable
	end
	if camera.HeadScale ~= S then
		camera.HeadScale = S
	end
	if not camera.HeadLocked then
		camera.HeadLocked = true
	end
end

local function update(dt)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	dt = math.clamp(dt, 1 / 240, 1 / 30)

	configureCamera(camera)
	if workspace.Gravity ~= CONFIG.Gravity then
		workspace.Gravity = CONFIG.Gravity
	end

	-- 1. Headset pose (tracking space, scaled to world studs)
	local headUser = VRService:GetUserCFrame(Enum.UserCFrame.Head)
	local headLocal = headUser.Position * S

	if needsCalibrate then
		neutral = headLocal
		needsCalibrate = false
	end

	-- 2. Turning
	handleTurning(headLocal, dt)

	-- 3. Room-scale: if you walk/lean too far from the body, drag the body along (stops at walls)
	local rot = CFrame.Angles(0, yaw, 0)
	local lean = rot * (headLocal - neutral)
	local flat = Vector3.new(lean.X, 0, lean.Z)
	if flat.Magnitude > LEAN_LIMIT then
		local excess = flat.Unit * (flat.Magnitude - LEAN_LIMIT)
		local move = excess
		local result = workspace:Spherecast(body.Position, BODY_R, excess, rayParams)
		if result then
			move = excess.Unit * math.max(result.Distance - SKIN, 0)
		end
		body.CFrame += move
		neutral += rot:Inverse() * move
	end

	-- 4. The rig origin follows the physics body. The body position is extrapolated to the current
	--    render time so the camera doesn't judder between physics steps.
	local ex = math.min(os.clock() - lastStepClock, 1 / 30)
	local bodyPos = body.Position + body.AssemblyLinearVelocity * ex
	originCF = CFrame.new(bodyPos + Vector3.new(0, HEAD_UP, 0) - rot * neutral) * rot
	local headWorld = originCF * headLocal

	-- 5. Move each hand's constraint target to its controller
	for _, arm in arms do
		local userCF = VRService:GetUserCFrame(arm.userCFrame)
		local targetCF = originCF * CFrame.new(userCF.Position * S) * userCF.Rotation * CFrame.new(HAND_OFFSET)
		arm.targetAtt.WorldCFrame = targetCF

		local hand = arm.hand
		if arm.needsSnap or (hand.Position - targetCF.Position).Magnitude > MAX_HAND_DIST then
			hand.CFrame = targetCF
			hand.AssemblyLinearVelocity = Vector3.zero
			hand.AssemblyAngularVelocity = Vector3.zero
			arm.needsSnap = false
		end
	end

	-- 6. Camera. With HeadLocked, Roblox adds the headset pose on top of this CFrame.
	camera.CFrame = originCF
	camera.Focus = CFrame.new(headWorld)

	-- 7. Torso + IK arms (arms reach the physical hands)
	local headCF = originCF * CFrame.new(headLocal) * headUser.Rotation
	local look = headCF.LookVector
	local flatLook = Vector3.new(look.X, 0, look.Z)
	if flatLook.Magnitude > 0.25 then
		local target = math.atan2(-flatLook.X, -flatLook.Z)
		local diff = (target - bodyYaw + math.pi) % (2 * math.pi) - math.pi
		bodyYaw += diff * math.min(1, dt * 12)
	end
	local yawCF = CFrame.Angles(0, bodyYaw, 0)
	local neck = headWorld - Vector3.new(0, NECK_DROP, 0)
	local bodyCF = CFrame.new(neck) * yawCF

	torso.CFrame = bodyCF * CFrame.new(0, -TORSO_H / 2, 0)

	for _, arm in arms do
		local handPos = arm.hand.Position + arm.hand.AssemblyLinearVelocity * ex
		local shoulder = (bodyCF * CFrame.new(arm.side * SHOULDER_W, 0, 0)).Position
		local pole = bodyCF:VectorToWorldSpace(Vector3.new(arm.side * 0.8, -1, 0.5))
		local elbow = solveElbow(shoulder, handPos, pole)

		placeSegment(arm.upper, shoulder, elbow)
		placeSegment(arm.fore, elbow, handPos)
		arm.shoulderBall.CFrame = CFrame.new(shoulder)
		arm.elbowBall.CFrame = CFrame.new(elbow)
	end

	-- 8. Keep the real character glued to the body (so the server, killbricks, etc. see you)
	local char = player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp then
		hrp.CFrame = CFrame.new(neck - Vector3.new(0, TORSO_H / 2, 0)) * yawCF
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.AssemblyAngularVelocity = Vector3.zero
		local hum = char:FindFirstChildOfClass("Humanoid")
		if hum and not hum.PlatformStand then
			hum.PlatformStand = true
		end
	end

	-- 9. Speed cap + fell out of the world
	local velocity = body.AssemblyLinearVelocity
	if velocity.Magnitude > MAX_SPEED then
		body.AssemblyLinearVelocity = velocity.Unit * MAX_SPEED
	end
	if body.Position.Y < workspace.FallenPartsDestroyHeight + 50 then
		placeRig(spawnFloor, spawnYaw)
	end

	if not started then
		started = true
		log("Running. HeadScale", S, "- if something looks wrong, check the Output window for errors.")
	end
end

local lastErrorTime = 0
RunService:BindToRenderStep("GorillaVR", Enum.RenderPriority.Last.Value, function(dt)
	local ok, err = xpcall(update, debug.traceback, dt)
	if not ok and os.clock() - lastErrorTime > 3 then
		lastErrorTime = os.clock()
		warn("[GorillaVR] Error in update loop:\n" .. tostring(err))
	end
end)
