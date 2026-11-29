-- Server-side login rate limit
-- ============================
--
-- This file is part of Snap Cloud.
--
-- Snap Cloud is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as
-- published by the Free Software Foundation, either version 3 of
-- the License, or (at your option) any later version.
--
-- This program is distributed in the hope that it will be useful,
-- but WITHOUT ANY WARRANTY; without even the implied warranty of
-- MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
-- GNU Affero General Public License for more details.
--
-- You should have received a copy of the GNU Affero General Public License
-- along with this program.  If not, see <http://www.gnu.org/licenses/>.
--
--
-- Counts failed logins per username and per client address in the
-- `login_limits` shared dict (declared in nginx.conf), which all nginx
-- workers share. Unlike the counters of validation.lua >> rate_limit, which
-- live in the session cookie, a client cannot reset these by dropping its
-- cookie.
--
-- Usage, in the login handler:
--   local wait = limiter.attempt(username, ip)   -- before the password check
--   if wait then (refuse, retry in `wait` seconds) end
--   ...
--   limiter.succeeded(username, ip)              -- once the password matched
--
-- An attempt is counted when it starts and given back when it succeeds, so
-- requests sent in parallel cannot all slip under the limit before the first
-- failure is recorded. A refused attempt never reaches the password check.
--
-- Each counter is a fixed window: it starts at the first counted attempt and
-- is forgotten WINDOW seconds later, whatever happens in between.

local limiter = {}

-- Seconds a counter lives.
limiter.WINDOW = 15 * 60

-- Failed logins allowed for one username per window, from any address.
-- A person who mistypes a password a few times stays far below it; a
-- successful login clears the count. Guessing is capped at 10 tries per
-- 15 minutes per account, however many addresses or cookies are used.
limiter.MAX_PER_USERNAME = 10

-- Failed logins allowed from one address per window, for any usernames.
-- Deliberately high: a whole school can share one address (NAT). A class of
-- 35 in which every student fails 8 times in 15 minutes makes 280 failures.
-- Successful logins do not count. This limit only stops one address from
-- keeping the workers busy with password checks or spraying many accounts.
limiter.MAX_PER_ADDRESS = 300

local function dict()
    local shared = ngx.shared.login_limits
    if not shared then
        -- Fail open: a missing dict (nginx.conf not reloaded yet) must not
        -- lock everybody out.
        ngx.log(ngx.ERR, 'login_limits shared dict is missing; ' ..
            'logins are not rate limited')
    end
    return shared
end

-- Usernames can be 200 characters long; hash them to keep keys small.
local function username_key(username)
    return 'u:' .. ngx.md5(tostring(username or ''):lower())
end

local function address_key(address)
    return 'a:' .. tostring(address or '')
end

-- Count one attempt on key. Returns nil when it is within max, or the
-- number of seconds until the counter is forgotten when it is over.
local function count(shared, key, max)
    local value = shared:incr(key, 1, 0, limiter.WINDOW)
    -- incr only fails when the dict is out of memory: let the login through.
    if not value or value <= max then return nil end
    local ttl = shared:ttl(key)
    if not ttl or ttl <= 0 then ttl = limiter.WINDOW end
    return math.ceil(ttl)
end

local function give_back(shared, key)
    local value = shared:incr(key, -1)
    if value and value <= 0 then shared:delete(key) end
end

-- Call before checking a password. Returns nil when the login may proceed,
-- or the seconds to wait when the username or the address is over its limit.
function limiter.attempt(username, address)
    local shared = dict()
    if not shared then return nil end
    local address_wait =
        count(shared, address_key(address), limiter.MAX_PER_ADDRESS)
    -- An address over its limit is refused without touching a username
    -- counter. Otherwise it could fill the dict with counters for made-up
    -- usernames and push out the counter of an account under attack.
    if address_wait then return address_wait end
    return count(shared, username_key(username), limiter.MAX_PER_USERNAME)
end

-- Call once the password matched: the attempt was not a failure, and the
-- account's owner starts with a clean count.
function limiter.succeeded(username, address)
    local shared = dict()
    if not shared then return end
    shared:delete(username_key(username))
    give_back(shared, address_key(address))
end

return limiter
