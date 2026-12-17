-- Books room for one email on all limits of a name, or on none of them.
-- Times are in microseconds.
--
-- KEYS  first the pause: a string, the time until which no limit has room
--       then one per limit, with what is booked:
--         spaced:  a string, the time from which the next email may go
--         counted: a hash of block number => emails sent in that block
--       then one per limit in the same form, with what refused jobs plan to
--       send later: the line
-- ARGV  cost, longest wait (-1 to book whatever the wait and send at once),
--       1 to join the line when refused or else 0,
--       longest place that joins the line (-1 for any),
--       then for each limit: mode, count, period, block length
--
-- Returns {1, wait, -1} when booked, {0, wait, place} when the wait is too long.
-- The place is the time until a refused job should come back, or -1.

local cost = tonumber(ARGV[1])
local max_wait = tonumber(ARGV[2])
local join_line = ARGV[3] == '1'
local longest_place = tonumber(ARGV[4])

local time = redis.call('TIME')
local now = time[1] * 1000000 + time[2]

local function int(number)
  return string.format('%.0f', number)
end

local function ms_until(at)
  return int(math.ceil((at - now) / 1000))
end

-- A block counts until its newest possible email is out of the time frame.
local function expires_at(limit, number)
  return (number + 1) * limit.block + limit.period
end

-- Reads a counted hash. Returns its blocks that still count, and the rest.
local function read_blocks(key, still_counts)
  local entries = redis.call('HGETALL', key)
  local blocks, old = {}, {}
  for i = 1, #entries, 2 do
    local number = tonumber(entries[i])
    if still_counts(number) then
      blocks[#blocks + 1] = {number = number, emails = tonumber(entries[i + 1])}
    else
      old[#old + 1] = entries[i]
    end
  end
  return blocks, old
end

-- The first time at which enough of these blocks have expired.
local function room_at(limit, blocks)
  local at = now
  local too_many = cost - limit.count
  for _, block in ipairs(blocks) do
    too_many = too_many + block.emails
  end
  table.sort(blocks, function(a, b) return a.number < b.number end)
  for _, block in ipairs(blocks) do
    if too_many <= 0 then break end
    too_many = too_many - block.emails
    at = math.max(at, expires_at(limit, block.number))
  end
  return at
end

local function add_to_block(key, old, number)
  if #old > 0 then
    redis.call('HDEL', key, unpack(old))
  end
  redis.call('HINCRBY', key, int(number), cost)
end

local function newest(blocks, number)
  for _, block in ipairs(blocks) do
    number = math.max(number, block.number)
  end
  return number
end

-- First find the earliest time at which every limit has room. From then on they
-- all keep having room, so the latest of their times is right for all of them.
local limits = {}
local number_of_limits = (#KEYS - 1) / 2
local start = math.max(now, tonumber(redis.call('GET', KEYS[1]) or 0))
local send_at = start

for i = 1, number_of_limits do
  local at = 4 + (i - 1) * 4
  local limit = {
    key = KEYS[1 + i],
    line_key = KEYS[1 + number_of_limits + i],
    mode = ARGV[at + 1],
    count = tonumber(ARGV[at + 2]),
    period = tonumber(ARGV[at + 3]),
    block = tonumber(ARGV[at + 4]),
  }
  limits[i] = limit

  if limit.mode == 'spaced' then
    limit.interval = math.ceil(cost * limit.period / limit.count)
    limit.free_at = tonumber(redis.call('GET', limit.key) or 0)
    send_at = math.max(send_at, limit.free_at)
  else
    limit.blocks, limit.old = read_blocks(limit.key, function(number)
      return expires_at(limit, number) > now
    end)
    send_at = math.max(send_at, room_at(limit, limit.blocks))
  end
end

local wait = send_at - now

if max_wait >= 0 and wait > max_wait then
  if not join_line then
    return {0, wait, -1}
  end

  -- Find the first time with room for both the booked and the planned emails.
  local place = send_at
  local furthest
  for _, limit in ipairs(limits) do
    if limit.mode == 'spaced' then
      place = math.max(place, tonumber(redis.call('GET', limit.line_key) or 0))
    else
      -- Once their time has passed, planned emails are booked or planned again.
      limit.line, limit.old_line = read_blocks(limit.line_key, function(number)
        return number >= math.floor(now / limit.block)
      end)
      local all = {}
      for _, block in ipairs(limit.blocks) do all[#all + 1] = block end
      for _, block in ipairs(limit.line) do all[#all + 1] = block end
      place = math.max(place, room_at(limit, all))
      -- By then everything booked now has expired. Jobs whose place is further
      -- away come back at that time and join the line again.
      furthest = math.max(furthest or 0, start + limit.period + limit.block)
    end
  end

  furthest = math.max(furthest or place, send_at)
  if place > furthest then
    return {0, wait, furthest - now}
  end
  if longest_place >= 0 and place - now > longest_place then
    return {0, wait, place - now}
  end

  for _, limit in ipairs(limits) do
    if limit.mode == 'spaced' then
      local free_at = place + limit.interval
      redis.call('SET', limit.line_key, int(free_at), 'PX', ms_until(free_at))
    else
      local number = math.floor(place / limit.block)
      add_to_block(limit.line_key, limit.old_line, number)
      redis.call('PEXPIRE', limit.line_key, ms_until((newest(limit.line, number) + 1) * limit.block))
    end
  end

  return {0, wait, place - now}
end

if max_wait < 0 then
  send_at = now
end

-- Book it on every limit.
for _, limit in ipairs(limits) do
  if limit.mode == 'spaced' then
    local free_at = math.max(send_at, limit.free_at) + limit.interval
    -- Past free_at the key says nothing, so it can go a little later.
    redis.call('SET', limit.key, int(free_at), 'PX', ms_until(free_at + 1000000))
  else
    local number = math.floor(send_at / limit.block)
    add_to_block(limit.key, limit.old, number)
    redis.call('PEXPIRE', limit.key, ms_until(expires_at(limit, newest(limit.blocks, number))))
  end
end

return {1, wait, -1}
