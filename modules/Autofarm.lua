--========================================================--
-- Autofarm Module (Voxlblade)
-- Fly to Hitbox -> stick while alive -> next target
-- Offset X/Y/Z + optimized mob cache
--========================================================--

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

local MOB_NAMES = {
    "Buni", "DireBuni", "PlainsWoof", "Mageling", "Croakernaut",
    "LordFrogg", "Bulfrogg", "Toadzerker", "Dragigator", "Lilimonster",
    "Drone", "Bumblz", "Bomber", "QueenBumblz", "Puffball",
    "SporeBossMan", "Sporeling", "Lord Stratos Altolodon", "Whirlray",
    "Caci", "Slizard", "CaciKing", "StoneCleric", "VoidRoot",
    "Bowldur", "BastionGuardian", "StoneArcher", "StoneKnight",
    "CrazyHare", "BaniPrince", "RedRockHare", "Batty", "GlacialSnapper",
    "WinterWoof", "Delta-Spider", "Stalker", "Scow", "SteamGolem",
    "Omega-Batty", "DeepSpider", "BrainBurner", "Proto-Mungus",
    "Easter", "Grumpkin", "THEHALLOWSOUL",
}

local MOB_BY_LEN = table.clone(MOB_NAMES)
table.sort(MOB_BY_LEN, function(a, b)
    return #a > #b
end)

local MobLookup = {}
for _, name in ipairs(MOB_NAMES) do
    MobLookup[name] = true
end

------------------------------------------------------------
-- State
------------------------------------------------------------

local FarmEnabled = false
local FarmRunning = false

-- Auto input
local AutoLeftClick = false
local AutoRightClick = false
local AutoQ = false
local AutoR = false
local AUTOCLICK_DELAY = 0.1
local AutoInputRunning = false
local AutoInputToken = 0

-- Weapon equip (SwordEquipped attribute + Events.EquipWeapon)
local EquipWeaponRemote = nil
local LastEquipAttempt = 0
local EQUIP_COOLDOWN = 1.5
local WeaponAttrConn = nil
local WeaponCharConn = nil
local WeaponWatchToken = 0

local ActiveTween = nil
local ActiveMob = nil
local ActiveHitbox = nil
local Stuck = false

local TweenSpeed = 50
local StickDistance = 4

-- Move mode: "Fly" (tween) or "Teleport" (jump to the target)
local MoveMode = "Fly"

-- Target filter
local MaxTargetDistance = 0 -- 0 = no limit

-- Rollback: the server moved us back by more than this many studs while we glued to a target
local RollbackDistance = 30
local RollbackPauseSeconds = 1.0
local BlacklistSeconds = 8
local PausedUntil = 0
local LastStickPos = nil
local BadTargets = setmetatable({}, { __mode = "k" }) -- [mob] = os.clock() until
local RollbackCount = 0

-- Approach point: stand where the target is in line of sight and not inside geometry
local PickVisibleApproach = true
local ActiveOffset = nil
local ActiveOffsetFor = nil
local ActiveOffsetAt = 0
local APPROACH_RECHECK = 0.5

local NotifyWindow = nil
local LastNotify = 0

local OffsetX = 0
local OffsetY = 3
local OffsetZ = 0

local SelectedMobs = {}

-- Rest / search point (wait here when no selected mobs)
local RestPosition = nil -- Vector3
local UseRestPoint = true
local RestArriveDistance = 4
local AtRest = false

-- cache: [mob BasePart] = hitbox BasePart
local MobCache = {}
local CacheDirty = true
local LastCacheRebuild = 0
local CACHE_INTERVAL = 0.75

local HeartbeatConn = nil

------------------------------------------------------------
-- Character
------------------------------------------------------------

local function getRoot()
    local character = LocalPlayer.Character
    if not character then
        return nil
    end
    local root = character:FindFirstChild("HumanoidRootPart")
    if root and root:IsA("BasePart") then
        return root
    end
    return nil
end

local function isCharacterValid()
    local character = LocalPlayer.Character
    if not character then
        return false
    end
    local root = character:FindFirstChild("HumanoidRootPart")
    local humanoid = character:FindFirstChildOfClass("Humanoid")
    return root
        and root:IsA("BasePart")
        and humanoid
        and humanoid.Health > 0
end

------------------------------------------------------------
-- Mob helpers
------------------------------------------------------------

local function matchMobType(name)
    if type(name) ~= "string" then
        return nil
    end
    for _, kind in ipairs(MOB_BY_LEN) do
        if SelectedMobs[kind] then
            if name == kind then
                return kind
            end
            if name:sub(1, #kind) == kind then
                local rest = name:sub(#kind + 1)
                if rest == "" or rest:match("^%d") or rest:match("^[%s%-%_]") then
                    return kind
                end
            end
        end
    end
    return nil
end

local function getHitbox(mob)
    if not mob or not mob.Parent then
        return nil
    end
    local hitbox = mob:FindFirstChild("Hitbox")
    if hitbox and hitbox:IsA("BasePart") then
        return hitbox
    end
    return nil
end

local function isHitboxAlive(hitbox)
    return hitbox
        and hitbox.Parent
        and hitbox:IsA("BasePart")
end

local function isMobAlive(mob, hitbox)
    if not mob or not mob.Parent then
        return false
    end
    if not mob:IsA("BasePart") then
        return false
    end
    return isHitboxAlive(hitbox) and getHitbox(mob) == hitbox
end

local function getSelectedLookup(value)
    local selected = {}
    if type(value) ~= "table" then
        return selected
    end
    for _, name in ipairs(value) do
        if type(name) == "string" then
            selected[name] = true
        end
    end
    return selected
end

------------------------------------------------------------
-- Optimized cache (no GetDescendants every frame)
------------------------------------------------------------

local function tryRegister(inst)
    if not inst or not inst:IsA("BasePart") then
        return
    end
    if not matchMobType(inst.Name) then
        -- still allow cache by full lookup for rebuild
        local base = tostring(inst.Name):gsub("%d+$", "")
        if not MobLookup[base] then
            return
        end
    end
    local hitbox = getHitbox(inst)
    if hitbox then
        MobCache[inst] = hitbox
    end
end

local function rebuildCache()
    table.clear(MobCache)
    for _, inst in ipairs(Workspace:GetDescendants()) do
        if inst:IsA("BasePart") then
            local base = tostring(inst.Name):gsub("%d+$", "")
            if MobLookup[base] then
                local hitbox = getHitbox(inst)
                if hitbox then
                    MobCache[inst] = hitbox
                end
            end
        end
    end
    LastCacheRebuild = os.clock()
    CacheDirty = false
end

local function ensureCache()
    local now = os.clock()
    if CacheDirty or (now - LastCacheRebuild) >= CACHE_INTERVAL then
        rebuildCache()
    end
end

Workspace.DescendantAdded:Connect(function(inst)
    task.defer(function()
        tryRegister(inst)
        if inst.Name == "Hitbox" and inst.Parent then
            tryRegister(inst.Parent)
        end
    end)
end)

Workspace.DescendantRemoving:Connect(function(inst)
    if MobCache[inst] then
        MobCache[inst] = nil
    end
    if ActiveMob == inst then
        ActiveMob = nil
        ActiveHitbox = nil
        Stuck = false
    end
end)

------------------------------------------------------------
-- Target pick
------------------------------------------------------------

local function notify(title, text, kind)
    if not NotifyWindow or not NotifyWindow.Notify then
        return
    end
    local now = os.clock()
    if now - LastNotify < 2 then
        return
    end
    LastNotify = now
    pcall(function()
        NotifyWindow:Notify({
            Title = title,
            Text = text,
            Type = kind or "warn",
            Key = "autofarm:" .. tostring(title),
            Duration = 3,
        })
    end)
end

local function findNearestMob()
    if next(SelectedMobs) == nil then
        return nil, nil
    end

    local root = getRoot()
    if not root then
        return nil, nil
    end

    ensureCache()

    local bestMob, bestHitbox = nil, nil
    local bestDist = math.huge
    local origin = root.Position

    local now = os.clock()

    for mob, hitbox in pairs(MobCache) do
        if isMobAlive(mob, hitbox) and matchMobType(mob.Name) then
            local d = (origin - hitbox.Position).Magnitude
            local banned = BadTargets[mob] and BadTargets[mob] > now
            local tooFar = MaxTargetDistance > 0 and d > MaxTargetDistance
            if not banned and not tooFar and d < bestDist then
                bestDist = d
                bestMob = mob
                bestHitbox = hitbox
            end
        else
            MobCache[mob] = nil
        end
    end

    return bestMob, bestHitbox
end

------------------------------------------------------------
-- Offset CFrame on hitbox
------------------------------------------------------------

local function approachParams(mob, hitbox)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local ignore = {}
    if LocalPlayer.Character then
        table.insert(ignore, LocalPlayer.Character)
    end
    if mob then
        table.insert(ignore, mob)
    end
    if hitbox then
        table.insert(ignore, hitbox)
    end
    params.FilterDescendantsInstances = ignore
    return params
end

-- точка свободна: не внутри геометрии и с неё видно цель
local function isApproachClear(point, hitbox, params)
    local overlap = OverlapParams.new()
    overlap.FilterType = Enum.RaycastFilterType.Exclude
    overlap.FilterDescendantsInstances = params.FilterDescendantsInstances

    local okParts, parts = pcall(function()
        return Workspace:GetPartBoundsInRadius(point, 1.5, overlap)
    end)
    if okParts and parts then
        for _, part in ipairs(parts) do
            if part.CanCollide and part.Transparency < 1 and not part:IsA("Terrain") then
                return false
            end
        end
    end

    local dir = hitbox.Position - point
    if dir.Magnitude < 0.05 then
        return true
    end
    local hit = Workspace:Raycast(point, dir, params)
    return hit == nil
end

-- выбираем смещение: сначала заданное пользователем, потом повороты вокруг цели и подъём
local function chooseOffset(mob, hitbox)
    local base = Vector3.new(OffsetX, OffsetY, OffsetZ)
    if not PickVisibleApproach or not hitbox then
        return base
    end

    local params = approachParams(mob, hitbox)

    if isApproachClear(hitbox.Position + base, hitbox, params) then
        return base
    end

    local flat = Vector3.new(base.X, 0, base.Z)
    if flat.Magnitude < 1 then
        flat = Vector3.new(0, 0, math.max(StickDistance, 3))
    end

    for _, lift in ipairs({ 0, 3, 6 }) do
        for _, angle in ipairs({ 90, -90, 180, 45, -45, 135, -135 }) do
            local rot = CFrame.Angles(0, math.rad(angle), 0) * flat
            local cand = Vector3.new(rot.X, base.Y + lift, rot.Z)
            if isApproachClear(hitbox.Position + cand, hitbox, params) then
                return cand
            end
        end
    end

    return base
end

local function currentOffset(hitbox)
    local now = os.clock()
    if ActiveOffsetFor ~= hitbox or not ActiveOffset or (PickVisibleApproach and now - ActiveOffsetAt >= APPROACH_RECHECK) then
        ActiveOffset = chooseOffset(ActiveMob, hitbox)
        ActiveOffsetFor = hitbox
        ActiveOffsetAt = now
    end
    return ActiveOffset
end

local function targetCFrame(hitbox)
    local off = currentOffset(hitbox)
    local pos = hitbox.Position + off

    -- Face the mob only around the Y axis.
    -- This prevents the character from pitching/turning upside down
    -- when the Hitbox is above or below the player.
    local flatTarget = Vector3.new(hitbox.Position.X, pos.Y, hitbox.Position.Z)

    if (flatTarget - pos).Magnitude < 0.001 then
        return CFrame.new(pos)
    end

    return CFrame.lookAt(pos, flatTarget)
end

------------------------------------------------------------
-- Tween / stick
------------------------------------------------------------

local function stopTween()
    local tw = ActiveTween
    ActiveTween = nil
    if tw then
        pcall(function()
            tw:Cancel()
        end)
    end
end

local function unstick()
    Stuck = false
    stopTween()
    ActiveMob = nil
    ActiveHitbox = nil
    ActiveOffset = nil
    ActiveOffsetFor = nil
    LastStickPos = nil
end

-- сервер вернул позицию: бросаем цель, делаем паузу, цель на время не берём
local function handleRollback(distance)
    RollbackCount += 1
    if ActiveMob then
        BadTargets[ActiveMob] = os.clock() + BlacklistSeconds
    end
    unstick()
    PausedUntil = os.clock() + RollbackPauseSeconds
    notify("Rollback", string.format("Сервер вернул позицию (%.0f). Выбираю другую цель.", distance or 0), "warn")
end

local function stickTo(hitbox)
    local root = getRoot()
    if not root or not isHitboxAlive(hitbox) then
        return
    end
    root.CFrame = targetCFrame(hitbox)
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
    LastStickPos = root.Position
end

local function flyToHitbox(hitbox)
    local root = getRoot()
    if not root or not isHitboxAlive(hitbox) then
        return false
    end

    local goal = targetCFrame(hitbox)
    local dist = (root.Position - goal.Position).Magnitude

    if dist <= StickDistance then
        return true
    end

    stopTween()

    -- Teleport mode: jump straight to the target
    if MoveMode == "Teleport" then
        root.CFrame = goal
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
        return isHitboxAlive(hitbox)
    end

    local speed = math.max(1, TweenSpeed)
    local duration = math.max(0.05, dist / speed)

    local tw = TweenService:Create(
        root,
        TweenInfo.new(duration, Enum.EasingStyle.Linear, Enum.EasingDirection.Out),
        { CFrame = goal }
    )
    ActiveTween = tw
    tw:Play()

    local done = false
    local conn
    conn = tw.Completed:Connect(function()
        done = true
        if conn then
            conn:Disconnect()
        end
    end)

    local lastPos = root.Position

    while FarmEnabled and not done do
        if not isCharacterValid() or not isHitboxAlive(hitbox) then
            break
        end
        if ActiveTween ~= tw then
            break
        end
        -- сервер вернул нас назад посреди полёта
        local cur = getRoot()
        if cur then
            local jump = (cur.Position - lastPos).Magnitude
            if jump > RollbackDistance then
                if conn then
                    conn:Disconnect()
                end
                stopTween()
                handleRollback(jump)
                return false
            end
            lastPos = cur.Position
        end
        -- early stick if already close (target moved toward us)
        local r = getRoot()
        if r and (r.Position - targetCFrame(hitbox).Position).Magnitude <= StickDistance then
            done = true
            break
        end
        task.wait()
    end

    if conn then
        conn:Disconnect()
    end
    if ActiveTween == tw then
        stopTween()
    end

    return isHitboxAlive(hitbox)
end

------------------------------------------------------------
-- Auto input (Potassium)
------------------------------------------------------------

local function robloxWindowActive()
    return type(isrbxactive) == "function" and isrbxactive()
end

local function sendLeftClick()
    if not robloxWindowActive() then
        return
    end

    pcall(function()
        mouse1press()
        task.wait(0.05)
        mouse1release()
    end)
end

local function sendRightClick()
    if not robloxWindowActive() then
        return
    end

    pcall(function()
        mouse2press()
        task.wait(0.05)
        mouse2release()
    end)
end

local function sendKey(vk)
    if not robloxWindowActive() then
        return
    end

    pcall(function()
        keypress(vk)
        task.wait(0.05)
        keyrelease(vk)
    end)
end

local function anyAutoInputEnabled()
    return AutoLeftClick or AutoRightClick or AutoQ or AutoR
end

local function stopAutoInput()
    AutoInputToken += 1
    AutoInputRunning = false
end

local function startAutoInput()
    if AutoInputRunning then
        return
    end

    AutoInputRunning = true
    AutoInputToken += 1
    local token = AutoInputToken

    task.spawn(function()
        while token == AutoInputToken and anyAutoInputEnabled() do
            -- Only send input when the farm is actually attached to a target.
            if FarmEnabled
                and FarmRunning
                and Stuck
                and isMobAlive(ActiveMob, ActiveHitbox) then

                if AutoLeftClick then
                    sendLeftClick()
                end

                if AutoRightClick then
                    sendRightClick()
                end

                if AutoQ then
                    sendKey(0x51) -- Q
                end

                if AutoR then
                    sendKey(0x52) -- R
                end
            end

            task.wait(AUTOCLICK_DELAY)
        end

        if token == AutoInputToken then
            AutoInputRunning = false
        end
    end)
end

------------------------------------------------------------
-- Heartbeat: while Stuck, glue to hitbox every frame
------------------------------------------------------------

local function bindHeartbeat()
    if HeartbeatConn then
        return
    end
    HeartbeatConn = RunService.Heartbeat:Connect(function()
        if not FarmEnabled or not Stuck then
            return
        end
        if not isCharacterValid() then
            unstick()
            return
        end
        if not isMobAlive(ActiveMob, ActiveHitbox) then
            unstick()
            return
        end
        local root = getRoot()
        if root and LastStickPos then
            local jump = (root.Position - LastStickPos).Magnitude
            if jump > RollbackDistance then
                handleRollback(jump)
                return
            end
        end
        stickTo(ActiveHitbox)
    end)
end

local function unbindHeartbeat()
    if HeartbeatConn then
        HeartbeatConn:Disconnect()
        HeartbeatConn = nil
    end
end

------------------------------------------------------------
-- Weapon equip watch (event-driven + rare safety poll)
-- No-op when already equipped; remote only if SwordEquipped ~= true
------------------------------------------------------------

local function getEquipWeaponRemote()
    if EquipWeaponRemote and EquipWeaponRemote.Parent then
        return EquipWeaponRemote
    end
    local events = ReplicatedStorage:FindFirstChild("Events")
    if not events then
        return nil
    end
    local remote = events:FindFirstChild("EquipWeapon")
    if remote then
        EquipWeaponRemote = remote
    end
    return EquipWeaponRemote
end

local function isWeaponEquipped()
    local character = LocalPlayer.Character
    if not character then
        return false
    end
    return character:GetAttribute("SwordEquipped") == true
end

local function tryEquipWeapon()
    if not FarmEnabled then
        return
    end
    if isWeaponEquipped() then
        return
    end

    local now = os.clock()
    if now - LastEquipAttempt < EQUIP_COOLDOWN then
        return
    end
    LastEquipAttempt = now

    local remote = getEquipWeaponRemote()
    if not remote then
        warn("[Autofarm] EquipWeapon remote not found")
        return
    end

    local ok, err = pcall(function()
        if remote:IsA("RemoteFunction") then
            remote:InvokeServer()
        else
            remote:FireServer()
        end
    end)

    if not ok then
        warn("[Autofarm] EquipWeapon failed:", err)
        return
    end

    task.defer(function()
        task.wait(0.3)
        if not FarmEnabled then
            return
        end
        local character = LocalPlayer.Character
        if character and character:GetAttribute("SwordEquipped") == true then
            print("[Autofarm] weapon equipped:", character:GetAttribute("SwordType"))
        end
    end)
end

local function unbindWeaponWatch()
    WeaponWatchToken += 1
    if WeaponAttrConn then
        WeaponAttrConn:Disconnect()
        WeaponAttrConn = nil
    end
    if WeaponCharConn then
        WeaponCharConn:Disconnect()
        WeaponCharConn = nil
    end
end

local function bindWeaponAttr(character)
    if WeaponAttrConn then
        WeaponAttrConn:Disconnect()
        WeaponAttrConn = nil
    end
    if not character then
        return
    end
    WeaponAttrConn = character:GetAttributeChangedSignal("SwordEquipped"):Connect(function()
        if not FarmEnabled then
            return
        end
        if character:GetAttribute("SwordEquipped") ~= true then
            tryEquipWeapon()
        end
    end)
end

local function bindWeaponWatch()
    unbindWeaponWatch()
    local token = WeaponWatchToken

    bindWeaponAttr(LocalPlayer.Character)

    WeaponCharConn = LocalPlayer.CharacterAdded:Connect(function(character)
        if not FarmEnabled then
            return
        end
        bindWeaponAttr(character)
        task.defer(tryEquipWeapon)
    end)

    -- one shot on start
    tryEquipWeapon()

    -- safety net: only when unequipped; sleeps long while equipped
    task.spawn(function()
        while FarmEnabled and token == WeaponWatchToken do
            if isWeaponEquipped() then
                task.wait(3)
            else
                tryEquipWeapon()
                task.wait(EQUIP_COOLDOWN)
            end
        end
    end)
end

------------------------------------------------------------
-- Rest point (no targets -> go wait here)
------------------------------------------------------------

local function saveRestPosition()
    local root = getRoot()
    if not root then
        warn("[Autofarm] no character to save rest point")
        return false
    end
    RestPosition = root.Position
    print(string.format(
        "[Autofarm] rest point saved: %.1f, %.1f, %.1f",
        RestPosition.X, RestPosition.Y, RestPosition.Z
    ))
    return true
end

local function clearRestPosition()
    RestPosition = nil
    AtRest = false
    print("[Autofarm] rest point cleared")
end

local function flyToPosition(pos)
    local root = getRoot()
    if not root or not pos then
        return false
    end

    local goal = CFrame.new(pos)
    local dist = (root.Position - pos).Magnitude
    if dist <= RestArriveDistance then
        root.CFrame = goal
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
        return true
    end

    stopTween()

    if MoveMode == "Teleport" then
        root.CFrame = goal
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
        return true
    end

    local speed = math.max(1, TweenSpeed)
    local duration = math.max(0.05, dist / speed)
    local tw = TweenService:Create(
        root,
        TweenInfo.new(duration, Enum.EasingStyle.Linear, Enum.EasingDirection.Out),
        { CFrame = goal }
    )
    ActiveTween = tw
    tw:Play()

    local done = false
    local conn
    conn = tw.Completed:Connect(function()
        done = true
        if conn then
            conn:Disconnect()
        end
    end)

    while FarmEnabled and not done do
        if not isCharacterValid() then
            break
        end
        if ActiveTween ~= tw then
            break
        end
        -- abort rest travel if a mob appeared
        if next(SelectedMobs) ~= nil then
            local m = findNearestMob()
            if m then
                break
            end
        end
        local r = getRoot()
        if r and (r.Position - pos).Magnitude <= RestArriveDistance then
            done = true
            break
        end
        task.wait()
    end

    if conn then
        conn:Disconnect()
    end
    if ActiveTween == tw then
        stopTween()
    end

    root = getRoot()
    if root and (root.Position - pos).Magnitude <= RestArriveDistance + 2 then
        root.CFrame = CFrame.new(pos)
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
        return true
    end
    return false
end

local function goRestAndWait()
    if not UseRestPoint or not RestPosition then
        AtRest = false
        task.wait(0.15)
        return
    end

    unstick()
    AtRest = false

    local arrived = flyToPosition(RestPosition)
    if not FarmEnabled then
        return
    end

    if arrived then
        AtRest = true
    end

    -- sit at rest until a selected mob appears or farm stops
    while FarmEnabled do
        if next(SelectedMobs) ~= nil then
            local mob = findNearestMob()
            if mob then
                AtRest = false
                return
            end
        end

        -- stay glued to rest point lightly
        if RestPosition and isCharacterValid() then
            local root = getRoot()
            if root and (root.Position - RestPosition).Magnitude > RestArriveDistance then
                AtRest = false
                flyToPosition(RestPosition)
                if not FarmEnabled then
                    return
                end
                AtRest = true
            elseif root then
                root.AssemblyLinearVelocity = Vector3.zero
                root.AssemblyAngularVelocity = Vector3.zero
            end
        end

        task.wait(0.2)
    end
    AtRest = false
end

------------------------------------------------------------
-- Farm loop
------------------------------------------------------------

local function stopFarm()
    FarmEnabled = false
    unstick()
    stopAutoInput()
    unbindWeaponWatch()
end

local function startFarm()
    if FarmRunning then
        FarmEnabled = true
        bindHeartbeat()
        bindWeaponWatch()
        return
    end

    FarmEnabled = true
    FarmRunning = true
    bindHeartbeat()
    bindWeaponWatch()
    CacheDirty = true

    task.spawn(function()
        while FarmEnabled do
            if not isCharacterValid() then
                unstick()
                task.wait(0.03)
                continue
            end

            -- пауза после отката позиции
            if os.clock() < PausedUntil then
                task.wait(0.1)
                continue
            end

            -- no mob types selected OR none alive nearby -> rest point
            if next(SelectedMobs) == nil then
                goRestAndWait()
                continue
            end

            -- already stuck on living target
            if Stuck and isMobAlive(ActiveMob, ActiveHitbox) then
                AtRest = false
                task.wait(0.05)
                continue
            end

            -- target gone -> free
            if Stuck then
                unstick()
            end

            local mob, hitbox = findNearestMob()
            if not mob or not hitbox then
                goRestAndWait()
                continue
            end

            AtRest = false

            ActiveMob = mob
            ActiveHitbox = hitbox
            Stuck = false

            local ok = flyToHitbox(hitbox)
            if not FarmEnabled then
                break
            end

            if ok and isMobAlive(mob, hitbox) then
                -- glue
                Stuck = true
                ActiveMob = mob
                ActiveHitbox = hitbox
                stickTo(hitbox)
            else
                unstick()
                task.wait(0.05)
            end
        end

        unstick()
        unbindHeartbeat()
        FarmRunning = false
        stopAutoInput()
    end)
end

------------------------------------------------------------
-- GUI
------------------------------------------------------------

return function(Window, meta)
    NotifyWindow = Window

    local Tab = Window:CreateTab({
        Name = "BuniFarm",
        Icon = "AF",
        Order = (meta and meta.Order) or 15,
    })

    local FarmSection = Tab:CreateSection({ Name = "Farm" })

    FarmSection:AddToggle({
        Text = "Enable Farm",
        Default = false,
        ConfigKey = "autofarm.enabled",
        Callback = function(Value)
            if Value then
                startFarm()
            else
                stopFarm()
            end
        end,
    })

    FarmSection:AddButton({
        Text = "Start Farm",
        Callback = function()
            startFarm()
        end,
    })

    FarmSection:AddButton({
        Text = "Stop Farm",
        Callback = function()
            stopFarm()
        end,
    })

    ------------------------------------------------------------
    -- Movement
    ------------------------------------------------------------

    local MoveSection = Tab:CreateSection({ Name = "Movement" })

    MoveSection:AddDropdown({
        Text = "Move mode",
        Options = { "Fly", "Teleport" },
        Default = "Fly",
        ConfigKey = "autofarm.moveMode",
        Callback = function(Value)
            if type(Value) == "table" then
                Value = Value[1]
            end
            MoveMode = (Value == "Teleport") and "Teleport" or "Fly"
            stopTween()
        end,
    })

    MoveSection:AddSlider({
        Text = "Max target distance (0 = no limit)",
        Min = 0,
        Max = 2000,
        Default = 0,
        Increment = 10,
        ConfigKey = "autofarm.maxTargetDistance",
        Callback = function(Value)
            MaxTargetDistance = math.max(0, tonumber(Value) or 0)
        end,
    })

    MoveSection:AddToggle({
        Text = "Pick visible approach point",
        Default = true,
        ConfigKey = "autofarm.visibleApproach",
        Callback = function(Value)
            PickVisibleApproach = Value and true or false
            ActiveOffset = nil
        end,
    })

    MoveSection:AddSlider({
        Text = "Rollback distance",
        Min = 10,
        Max = 150,
        Default = 30,
        Increment = 5,
        ConfigKey = "autofarm.rollbackDistance",
        Callback = function(Value)
            RollbackDistance = math.max(5, tonumber(Value) or 30)
        end,
    })

    MoveSection:AddSlider({
        Text = "Tween Speed",
        Min = 1,
        Max = 500,
        Default = 50,
        Increment = 1,
        ConfigKey = "autofarm.tweenSpeed",
        Callback = function(Value)
            TweenSpeed = math.max(1, tonumber(Value) or 50)
            if ActiveTween then
                stopTween()
            end
        end,
    })

    MoveSection:AddSlider({
        Text = "Stick Distance",
        Min = 0.5,
        Max = 15,
        Default = 4,
        Increment = 0.5,
        ConfigKey = "autofarm.stickDistance",
        Callback = function(Value)
            StickDistance = math.max(0.5, tonumber(Value) or 4)
        end,
    })

    ------------------------------------------------------------
    -- Rest / search point
    ------------------------------------------------------------

    local RestSection = Tab:CreateSection({ Name = "Rest Point" })

    RestSection:AddLabel({
        Text = "If no selected mobs are nearby, return here and wait.",
    })

    RestSection:AddToggle({
        Text = "Use Rest Point",
        Default = true,
        ConfigKey = "autofarm.useRestPoint",
        Callback = function(Value)
            UseRestPoint = Value and true or false
            if not UseRestPoint then
                AtRest = false
            end
        end,
    })

    RestSection:AddButton({
        Text = "Save Rest Point (current position)",
        Callback = function()
            saveRestPosition()
        end,
    })

    RestSection:AddButton({
        Text = "Clear Rest Point",
        Callback = function()
            clearRestPosition()
        end,
    })

    RestSection:AddButton({
        Text = "Print Rest Point",
        Callback = function()
            if RestPosition then
                print(string.format(
                    "[Autofarm] rest: %.2f, %.2f, %.2f | atRest=%s",
                    RestPosition.X, RestPosition.Y, RestPosition.Z,
                    tostring(AtRest)
                ))
            else
                print("[Autofarm] rest point not set")
            end
        end,
    })

    ------------------------------------------------------------
    -- Offset (hero relative to Hitbox)
    ------------------------------------------------------------

    local OffSection = Tab:CreateSection({ Name = "Offset (X Y Z)" })

    OffSection:AddLabel({
        Text = "Position of character relative to Hitbox while stuck / flying in.",
    })

    OffSection:AddSlider({
        Text = "Offset X",
        Min = -20,
        Max = 20,
        Default = 0,
        Increment = 0.5,
        ConfigKey = "autofarm.offsetX",
        Callback = function(Value)
            OffsetX = tonumber(Value) or 0
        end,
    })

    OffSection:AddSlider({
        Text = "Offset Y",
        Min = -20,
        Max = 20,
        Default = 3,
        Increment = 0.5,
        ConfigKey = "autofarm.offsetY",
        Callback = function(Value)
            OffsetY = tonumber(Value) or 3
        end,
    })

    OffSection:AddSlider({
        Text = "Offset Z",
        Min = -20,
        Max = 20,
        Default = 0,
        Increment = 0.5,
        ConfigKey = "autofarm.offsetZ",
        Callback = function(Value)
            OffsetZ = tonumber(Value) or 0
        end,
    })

    ------------------------------------------------------------
    -- Mobs
    ------------------------------------------------------------

    local MobSection = Tab:CreateSection({ Name = "Mob Types" })

    -- Nothing is selected on startup.
    SelectedMobs = {}

    MobSection:AddDropdown({
        Text = "Select Mobs",
        Options = MOB_NAMES,
        MultiSelect = true,
        Default = {},
        ConfigKey = "autofarm.mobs",
        Callback = function(Value)
            SelectedMobs = getSelectedLookup(Value)
            CacheDirty = true
            if next(SelectedMobs) == nil then
                unstick()
            end
        end,
    })

    ------------------------------------------------------------
    -- Auto Clicker
    ------------------------------------------------------------

    local AutoClickSection = Tab:CreateSection({
        Name = "Auto Clicker"
    })

    AutoClickSection:AddToggle({
        Text = "Left Click",
        Default = false,
        ConfigKey = "autofarm.autoClick.left",
        Callback = function(Value)
            AutoLeftClick = Value
            if Value then
                startAutoInput()
            elseif not anyAutoInputEnabled() then
                stopAutoInput()
            end
        end,
    })

    AutoClickSection:AddToggle({
        Text = "Right Click",
        Default = false,
        ConfigKey = "autofarm.autoClick.right",
        Callback = function(Value)
            AutoRightClick = Value
            if Value then
                startAutoInput()
            elseif not anyAutoInputEnabled() then
                stopAutoInput()
            end
        end,
    })

    AutoClickSection:AddToggle({
        Text = "Q",
        Default = false,
        ConfigKey = "autofarm.autoClick.q",
        Callback = function(Value)
            AutoQ = Value
            if Value then
                startAutoInput()
            elseif not anyAutoInputEnabled() then
                stopAutoInput()
            end
        end,
    })

    AutoClickSection:AddToggle({
        Text = "R",
        Default = false,
        ConfigKey = "autofarm.autoClick.r",
        Callback = function(Value)
            AutoR = Value
            if Value then
                startAutoInput()
            elseif not anyAutoInputEnabled() then
                stopAutoInput()
            end
        end,
    })

    AutoClickSection:AddLabel({
        Text = "3 sec delay. Roblox window must be active.",
    })

    ------------------------------------------------------------
    -- Keybind
    ------------------------------------------------------------

    local KeybindSection = Tab:CreateSection({ Name = "Keybind" })

    KeybindSection:AddKeybind({
        Text = "Toggle Farm",
        Default = Enum.KeyCode.Unknown,
        ConfigKey = "autofarm.toggleKey",
        Callback = function()
            if FarmEnabled then
                stopFarm()
            else
                startFarm()
            end
        end,
    })
end
