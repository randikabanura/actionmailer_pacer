-- Returns how much of each limit is used: for a spaced limit the emails booked
-- ahead, for a counted limit the emails in its time frame.
--
-- KEYS  one per limit, as in book.lua
-- ARGV  for each limit: mode, count, period, block length

local time = redis.call('TIME')
local now = time[1] * 1000000 + time[2]
local used = {}

for i, key in ipairs(KEYS) do
  local at = (i - 1) * 4
  local count = tonumber(ARGV[at + 2])
  local period = tonumber(ARGV[at + 3])
  local block = tonumber(ARGV[at + 4])

  if ARGV[at + 1] == 'spaced' then
    local free_at = tonumber(redis.call('GET', key) or 0)
    used[i] = math.ceil(math.max(free_at - now, 0) * count / period)
  else
    local entries = redis.call('HGETALL', key)
    used[i] = 0
    for j = 1, #entries, 2 do
      if (tonumber(entries[j]) + 1) * block + period > now then
        used[i] = used[i] + tonumber(entries[j + 1])
      end
    end
  end
end

return used
