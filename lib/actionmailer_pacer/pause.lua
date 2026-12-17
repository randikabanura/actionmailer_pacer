-- Pauses a name: until then, its limits have no room. Never shortens a pause.
--
-- KEYS  the pause, a string with the time at which it ends
-- ARGV  length of the pause in microseconds

local time = redis.call('TIME')
local now = time[1] * 1000000 + time[2]
local ends_at = now + tonumber(ARGV[1])

if ends_at > now and ends_at > tonumber(redis.call('GET', KEYS[1]) or 0) then
  redis.call('SET', KEYS[1], string.format('%.0f', ends_at), 'PX', math.ceil((ends_at - now) / 1000))
end

return 1
