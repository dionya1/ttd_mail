if not game:IsLoaded() then game.Loaded:Wait() end
if getgenv().__TTDAutoMail then getgenv().__TTDAutoMail.Stop() end

local Settings = getgenv().AutoMailSettings or {
    AutoWalk = true,      -- walk to the Post Office when out of the zone
    CheckInterval = 4,    -- idle poll while out of the zone (s)
    ClaimDelay = 2.5,     -- base pause between claims (s)
    ClaimJitter = 2.0,    -- extra random pause (s)
    DryRun = false,       -- true = log what would be claimed, click nothing
    AntiAfk = true,       -- stop Roblox's 20-minute idle kick
}

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local LP = Players.LocalPlayer
local PathfindingService = game:GetService("PathfindingService")
local MF = require(RS:WaitForChild("MultiboxFramework"))
local Network = MF.Network

local CANARY = "please ban me"

local running = true
local claimedIds = {}
local loggedOnce = {}

local function log(...) print("[AutoMail]", ...) end
local function logOnce(key, ...)
    if loggedOnce[key] then return end
    loggedOnce[key] = true
    log(...)
end

-- 1. canary filter ---------------------------------------------------------
-- One narrow wrapper around Fire. It is kept as a global so the loop can
-- re-assert it if the framework ever rebuilds its Network table.
local function ensureFilter()
    local state = getgenv().__TTDCanaryState
    if not state then
        state = { original = Network.Fire, blocked = 0 }
        state.wrapper = function(name, ...)
            if name == CANARY then
                state.blocked = state.blocked + 1
                return
            end
            return state.original(name, ...)
        end
        getgenv().__TTDCanaryState = state
    end
    if Network.Fire ~= state.wrapper then
        Network.Fire = state.wrapper
    end
    return state
end
local canaryState = ensureFilter()

-- 1b. anti-AFK --------------------------------------------------------------
-- Roblox fires LocalPlayer.Idled after ~2 minutes without input and kicks at
-- 20. A virtual right click on Idled counts as input and resets that timer.
local afkConnection
if Settings.AntiAfk ~= false then
    local VirtualUser = game:GetService("VirtualUser")
    afkConnection = LP.Idled:Connect(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
        log("anti-afk: idle input sent")
    end)
end

-- 2. zone ------------------------------------------------------------------
local lobby = nil -- the map currently replicated (Lobby in the lobby, other maps in a match)
local zonePart
task.spawn(function()
    while running do
        if not zonePart or not zonePart.Parent then
            zonePart = nil
            local ok, zoneParts = pcall(function() return require(RS:WaitForChild("ZoneParts")) end)
            if ok and type(zoneParts) == "table" then
                local ok2, part = pcall(function() return zoneParts.Wait("PostOfficeZone") end)
                if ok2 and part then zonePart = part end
            end
        end
        task.wait(2)
    end
end)

-- Strictly inside the zone box, at least `inset` studs from every face.
-- The zone part is rotated (its local Y lies horizontal), so no per-axis
-- slack: the root must really be within the box the game checks against.
local function inZone(rootOrPos, inset)
    if not zonePart or not zonePart.Parent or not rootOrPos then return false end
    local pos = typeof(rootOrPos) == "Vector3" and rootOrPos or rootOrPos.Position
    local ok, rel = pcall(function() return zonePart.CFrame:PointToObjectSpace(pos) end)
    if not ok then return false end
    local half = zonePart.Size / 2 - Vector3.one * (inset or 1.5)
    return math.abs(rel.X) <= half.X
        and math.abs(rel.Y) <= half.Y
        and math.abs(rel.Z) <= half.Z
end

-- The game opens the Post Office frame by itself once you are inside the
-- zone, so an open frame is as good as an exact position match.
local function frameOpen()
    local gui = LP:FindFirstChild("PlayerGui")
    local lobbyGui = gui and gui:FindFirstChild("Lobby")
    local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
    return po ~= nil and po.Visible
end

local function getCharacter()
    local char = LP.Character
    if not char then return nil, nil end
    return char:FindFirstChildOfClass("Humanoid"), char:FindFirstChild("HumanoidRootPart")
end

-- 3. walking ---------------------------------------------------------------
-- Walking only (Humanoid:MoveTo), no CFrame changes. The zone's centre holds
-- the mailbox prop, so goals are points on the ground around it. A path is
-- tried with progressively thinner agents; while following it, stalls get a
-- jump, a real stuck or a Blocked path triggers a re-plan from where we are,
-- and if no path exists we head straight for it and steer around obstacles.
local AGENTS = {
    { AgentRadius = 2,   AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 },
    { AgentRadius = 1.5, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 },
    { AgentRadius = 1,   AgentHeight = 4, AgentCanJump = true, WaypointSpacing = 3 },
}

local function flat(v) return Vector3.new(v.X, 0, v.Z) end

-- Hazards: touch triggers in the lobby that move the player somewhere else
-- (portals, match lifts, the Trading Plaza portal, other area zones). Each
-- gets a local-only invisible solid block over it, so neither the pathfinder
-- nor a straight walk can step into it; paths that still cross one are dropped.
local HAZARD_MARGIN = 2
local hazards, blockerFolder = {}, nil

local function isHazard(part)
    if part == zonePart or not part:IsA("BasePart") then return false end
    if part.CanCollide or not part.CanTouch then return false end
    local parent = part.Parent
    if part.Name == "PortalFill" then return true end
    if part.Name == "Area" and parent and parent.Name == "Lift" then return true end
    if parent and parent.Name == "Zone" then return true end
    if part:FindFirstAncestor("Teleports") or part:FindFirstAncestor("AdminAbuseTeleporters") then
        return math.max(part.Size.X, part.Size.Y, part.Size.Z) >= 3
    end
    return false
end

local function insideBox(cf, size, pos, margin)
    local rel = cf:PointToObjectSpace(pos)
    local half = size / 2 + Vector3.new(margin, margin, margin)
    return math.abs(rel.X) <= half.X and math.abs(rel.Y) <= half.Y and math.abs(rel.Z) <= half.Z
end

local function buildHazards()
    if blockerFolder and blockerFolder.Parent then return end
    local stale = workspace:FindFirstChild("__AutoMailBlockers")
    if stale then stale:Destroy() end -- left over from an earlier run
    hazards = {}
    blockerFolder = Instance.new("Folder")
    blockerFolder.Name = "__AutoMailBlockers"
    local map = zonePart:FindFirstAncestor("Lobby") or workspace
    local _, root = getCharacter()
    for _, d in ipairs(map:GetDescendants()) do
        if isHazard(d) then
            table.insert(hazards, { cf = d.CFrame, size = d.Size })
            -- don't wall the character in if it is already standing in one
            if not (root and insideBox(d.CFrame, d.Size, root.Position, HAZARD_MARGIN + 2)) then
                local b = Instance.new("Part")
                b.Anchored, b.CanCollide, b.CanTouch = true, true, false
                b.Transparency, b.CastShadow = 1, false
                b.Size = d.Size + Vector3.new(HAZARD_MARGIN, HAZARD_MARGIN, HAZARD_MARGIN) * 2
                b.CFrame = d.CFrame
                b.Parent = blockerFolder
            end
        end
    end
    blockerFolder.Parent = workspace
    log("hazard zones blocked:", #hazards)
end

local function clearHazards()
    if blockerFolder then blockerFolder:Destroy() end
    blockerFolder, hazards = nil, {}
end

local function pathCrossesHazard(waypoints)
    for _, wp in ipairs(waypoints) do
        for _, h in ipairs(hazards) do
            if insideBox(h.cf, h.size, wp.Position, HAZARD_MARGIN) then return true end
        end
    end
    return false
end

local function rayParams()
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local ignore = { zonePart.Parent }
    if LP.Character then table.insert(ignore, LP.Character) end
    if blockerFolder then table.insert(ignore, blockerFolder) end
    params.FilterDescendantsInstances = ignore
    return params
end

-- Ground points inside the zone, nearest side first.
local function groundGoals(root)
    local params = rayParams()
    local bottom = zonePart.Position.Y - zonePart.Size.Y / 2
    local goals = {}
    for _, radius in ipairs({ 4, 5, 3 }) do
        for i = 0, 7 do
            local a = i * math.pi / 4
            -- world-horizontal offsets (the zone part itself is rotated)
            local probe = zonePart.Position + Vector3.new(math.cos(a) * radius, 0, math.sin(a) * radius)
            local hit = workspace:Raycast(probe + Vector3.new(0, 15, 0), Vector3.new(0, -60, 0), params)
            if hit and hit.Normal.Y > 0.7 and hit.Position.Y <= bottom + 4 then
                table.insert(goals, hit.Position)
            end
        end
    end
    if #goals == 0 then
        table.insert(goals, Vector3.new(zonePart.Position.X + 5, bottom, zonePart.Position.Z))
    end
    table.sort(goals, function(a, b)
        return flat(a - root.Position).Magnitude < flat(b - root.Position).Magnitude
    end)
    return goals
end

local function findPath(root)
    local goals = groundGoals(root)
    for _, agent in ipairs(AGENTS) do
        for g = 1, math.min(4, #goals) do
            local path = PathfindingService:CreatePath(agent)
            local ok = pcall(function() path:ComputeAsync(root.Position, goals[g]) end)
            if ok and path.Status == Enum.PathStatus.Success
                and not pathCrossesHazard(path:GetWaypoints()) then
                return path, goals[g]
            end
        end
    end
    return nil, goals[1]
end

local function unseat(hum)
    if hum.Sit or hum.SeatPart then
        hum.Sit = false
        hum.Jump = true
        task.wait(0.3)
    end
end

-- "arrived" | "replan" | "stuck" | "dead"
local function followPath(path, hum, root)
    local waypoints = path:GetWaypoints()
    local current, blocked = 1, false
    local conn = path.Blocked:Connect(function(idx)
        if idx >= current then blocked = true end
    end)
    local function finish(result) conn:Disconnect() return result end

    for i = 2, #waypoints do
        current = i
        local wp = waypoints[i]
        if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
        hum:MoveTo(wp.Position)
        local started, lastPos, lastMove = tick(), root.Position, tick()
        while true do
            if not running then return finish("replan") end
            if hum.Health <= 0 or not root.Parent then return finish("dead") end
            if inZone(root) or frameOpen() then return finish("arrived") end
            if blocked then return finish("replan") end
            if flat(root.Position - wp.Position).Magnitude < 2.5 then break end
            if (root.Position - lastPos).Magnitude > 0.6 then
                lastPos, lastMove = root.Position, tick()
            elseif tick() - lastMove > 0.8 then
                hum.Jump = true
                hum:MoveTo(wp.Position) -- MoveTo times out after 8 s; re-issue
            end
            if tick() - lastMove > 3 or tick() - started > 10 then
                return finish("stuck")
            end
            task.wait(0.1)
        end
    end
    return finish((inZone(root) or frameOpen()) and "arrived" or "replan")
end

-- Step back and sideways a few studs, with a jump, to get off a snag.
local function wiggle(hum, root)
    local look = flat(root.CFrame.LookVector)
    if look.Magnitude < 0.1 then look = Vector3.new(0, 0, 1) end
    look = look.Unit
    local side = Vector3.new(-look.Z, 0, look.X) * (math.random() < 0.5 and -1 or 1)
    hum:MoveTo(root.Position - look * 4 + side * 4)
    hum.Jump = true
    task.wait(0.8)
end

-- No path: walk toward the goal, steering around whatever is in front.
local function steerToward(goal, hum, root, seconds)
    local params = rayParams()
    local t = tick()
    while running and tick() - t < seconds and not inZone(root) and not frameOpen() do
        if hum.Health <= 0 or not root.Parent then return end
        local dir = flat(goal - root.Position)
        if dir.Magnitude < 1 then break end
        dir = dir.Unit
        local chosen = dir
        for _, angle in ipairs({ 0, 35, -35, 70, -70, 110, -110 }) do
            local d = CFrame.Angles(0, math.rad(angle), 0):VectorToWorldSpace(dir)
            if not workspace:Raycast(root.Position, d * 5, params) then
                chosen = d
                break
            end
        end
        hum:MoveTo(root.Position + chosen * 8)
        if workspace:Raycast(root.Position - Vector3.new(0, 1.5, 0), chosen * 3, params) then
            hum.Jump = true -- low step or curb
        end
        task.wait(0.4)
    end
end

local function walkToPostOffice()
    local hum, root = getCharacter()
    if not hum or not root or not zonePart then return false end
    buildHazards()
    unseat(hum)

    local failures = 0
    local deadline = tick() + 90
    while running and tick() < deadline do
        hum, root = getCharacter()
        if not hum or not root or hum.Health <= 0 then return false end
        if inZone(root) or frameOpen() then return true end

        local path, goal = findPath(root)
        if path then
            logOnce("route", "route found:", #path:GetWaypoints(), "waypoints")
            local result = followPath(path, hum, root)
            if result == "arrived" then
                -- keep walking to the goal point so we stand well inside, not on the edge
                hum:MoveTo(goal)
                local t = tick()
                while running and tick() - t < 3 and flat(root.Position - goal).Magnitude > 1.5 do
                    task.wait(0.1)
                end
                return inZone(root) or frameOpen()
            end
            if result == "dead" then return false end
            if result == "stuck" then
                failures = failures + 1
                wiggle(hum, root)
            end
        else
            failures = failures + 1
            logOnce("pathfail", "no route from here -- walking straight and steering")
            steerToward(goal, hum, root, 4)
        end
        -- after repeated trouble, walk a bit without a path to change the start point
        if failures >= 3 then
            failures = 0
            steerToward(goal, hum, root, 3)
        end
    end
    return inZone(root) or frameOpen()
end

-- A ground point outside the zone, reachable in a straight line from here.
-- Used to step out and back in: the frame only opens on zone entry, so
-- leaving and returning is what re-opens it.
local function findStepOutPoint(root)
    if not zonePart then return nil end
    local params = rayParams()
    local center = zonePart.Position
    local best, bestDistance = nil, nil
    for _, radius in ipairs({ 16, 20, 24, 28, 34 }) do
        for i = 0, 15 do
            local angle = i * math.pi / 8
            local direction = Vector3.new(math.cos(angle), 0, math.sin(angle))
            local probe = Vector3.new(center.X, root.Position.Y + 12, center.Z) + direction * radius
            local ground = workspace:Raycast(probe, Vector3.new(0, -45, 0), params)
            if ground and ground.Normal.Y > 0.6 and not inZone(ground.Position) then
                local delta = flat(ground.Position - root.Position)
                if delta.Magnitude > 1 then
                    local blocked = workspace:Raycast(
                        root.Position + Vector3.new(0, 2, 0),
                        delta.Unit * delta.Magnitude,
                        params
                    )
                    if not blocked and (bestDistance == nil or delta.Magnitude < bestDistance) then
                        best, bestDistance = ground.Position, delta.Magnitude
                    end
                end
            end
        end
        if best then break end
    end
    return best
end

-- Plain Humanoid:MoveTo to one point, re-issued so it never times out.
local function walkToPoint(point, timeout)
    local hum, root = getCharacter()
    if not hum or not root then return false end
    local deadline = tick() + (timeout or 20)
    local lastPos, lastMove = root.Position, tick()
    while running and tick() < deadline do
        hum, root = getCharacter()
        if not hum or not root or hum.Health <= 0 then return false end
        if flat(root.Position - point).Magnitude < 3 then return true end
        hum:MoveTo(point)
        task.wait(0.4)
        if (root.Position - lastPos).Magnitude > 0.7 then
            lastPos, lastMove = root.Position, tick()
        elseif tick() - lastMove > 1.2 then
            hum.Jump = true
            lastMove = tick()
        end
    end
    return flat(root.Position - point).Magnitude < 3
end

-- Out of the zone, short pause, back to the Post Office: the game re-opens
-- the frame on entry. Walking only, same as a player.
local function leaveAndReturn()
    local hum, root = getCharacter()
    if not hum or not root then return false end
    local point = findStepOutPoint(root)
    if not point then
        logOnce("noexit", "no clear spot outside the zone to step to.")
        return false
    end
    log("stepping out of the zone...")
    if not walkToPoint(point, 20) then
        logOnce("exitfail", "could not walk out of the zone.")
        return false
    end
    task.wait(0.4 + math.random() * 0.6)
    log("going back in...")
    return walkToPostOffice()
end

-- 4. rendered list ---------------------------------------------------------
local function getReceiveFrame()
    local gui = LP:FindFirstChild("PlayerGui")
    local lobbyGui = gui and gui:FindFirstChild("Lobby")
    local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
    if not po or not po.Visible then return nil, nil end
    local rp = po.Menus and po.Menus:FindFirstChild("ReceivePackages")
    if not rp or not rp.Visible then return po, nil end
    return po, rp:FindFirstChild("ScrollingFrame")
end

-- The frame opens on the Send tab; switch to Packages (receive) through the
-- tab button's own handler, exactly like a click does.
local function openReceiveTab(po)
    local holder = po.ButtonSelection and po.ButtonSelection:FindFirstChild("Packages")
    local button = holder and holder:FindFirstChild("Packages")
    if not button then return false end
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.05)
        end
    end)
    setthreadidentity(before)
    return ok
end

local function pendingPackages(scrolling)
    local list = {}
    if not scrolling then return list end
    for _, child in ipairs(scrolling:GetChildren()) do
        if child:IsA("GuiObject") then
            local pkg = child:FindFirstChild("Package")
            local claim = pkg and pkg:FindFirstChild("Options") and pkg.Options:FindFirstChild("Claim")
            if claim and not claimedIds[child.Name] then
                table.insert(list, { id = child.Name, button = claim })
            end
        end
    end
    return list
end

-- 5. claim through the button's own handler --------------------------------
local function pressClaim(button)
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false, "no connections" end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok, err = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.08)
        end
    end)
    setthreadidentity(before)
    return ok, err
end

local function claimOnce()
    if not running then return false end
    local _, scrolling = getReceiveFrame()
    if not scrolling then return false end
    local pending = pendingPackages(scrolling)
    if #pending == 0 then return false end

    local entry = pending[1]
    if Settings.DryRun then
        log("dry run: would claim", entry.id)
        claimedIds[entry.id] = true
        return true
    end

    local ok, err = pressClaim(entry.button)
    claimedIds[entry.id] = true
    if ok then
        log("claimed", entry.id, "| canary blocked:", canaryState.blocked)
    else
        log("claim failed", entry.id, tostring(err))
    end
    return true
end

-- 6. loop ------------------------------------------------------------------
getgenv().__TTDAutoMail = {
    Stop = function()
        running = false
        clearHazards()
        if afkConnection then afkConnection:Disconnect() afkConnection = nil end
        log("stopped | canaries blocked this session:", canaryState.blocked)
    end,
    Status = function()
        local hum, root = getCharacter()
        local _, scrolling = getReceiveFrame()
        return {
            running = running,
            canaryBlocked = canaryState.blocked,
            inZone = inZone(root),
            zoneFound = zonePart ~= nil,
            frameVisible = scrolling ~= nil,
            pending = scrolling and #pendingPackages(scrolling) or 0,
            position = root and tostring(root.Position) or nil,
            health = hum and hum.Health or nil,
        }
    end,
}

task.spawn(function()
    log("started.")
    local walking = false
    local lastTabTry = 0
    local lastExitTry = 0
    while running do
        ensureFilter()
        local hum, root = getCharacter()

        if not zonePart then
            logOnce("nozone", "waiting for the lobby zone part...")
            task.wait(2)
        elseif not root or not hum then
            task.wait(1)
        elseif Settings.AutoWalk and not (inZone(root) or frameOpen()) then
            if not walking then
                walking = true
                log("walking to the Post Office...")
            end
            walkToPostOffice()
            if inZone(root) or frameOpen() then
                walking = false
                log("arrived at the Post Office.")
            end
            task.wait(0.5)
        else
            walking = false
            local po, scrolling = getReceiveFrame()
            if not po then
                -- Frame closed while standing in the zone. The game only opens
                -- it on entry, so step out and walk back in to get it fresh.
                if Settings.AutoWalk and inZone(root) and tick() - lastExitTry > 12 then
                    lastExitTry = tick()
                    log("frame closed -- stepping out and coming back in.")
                    leaveAndReturn()
                else
                    logOnce("closed", "at the Post Office, waiting for the game to open the frame.")
                end
            elseif not scrolling then
                if tick() - lastTabTry > 3 then
                    lastTabTry = tick()
                    if openReceiveTab(po) then
                        logOnce("tab", "switched to the Packages (receive) tab.")
                    else
                        logOnce("tabfail", "could not find the Packages tab button.")
                    end
                    task.wait(0.8)
                else
                    task.wait(0.5)
                end
            else
                loggedOnce.closed = nil
                loggedOnce.tab = nil
                while running and claimOnce() do
                    task.wait(Settings.ClaimDelay + math.random() * Settings.ClaimJitter)
                end
            end
            task.wait(Settings.CheckInterval)
        end
    end
end)
