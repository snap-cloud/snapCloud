-- CORS module
-- ===========
--
-- The origins that may call the API from a browser, with the user's cookies.
--
-- Entries are host names. Each one allows exactly the origin https://<host>:
-- no other scheme, no port, no subdomains. An entry that already has a scheme
-- (the chrome-extension ones, or an http:// origin added on purpose) is
-- matched exactly as written. This module returns the resulting set of full
-- origins, to be looked up with the request's Origin header as is.
--
-- A plain http origin can be forged by anyone on the visitor's network, so
-- think twice before adding one.
--
-- Written by Bernat Romagosa and Michael Ball
--
-- Copyright (C) 2026 by Bernat Romagosa and Michael Ball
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

local domain_allowed = {}
domain_allowed['snap.berkeley.edu'] = true
-- This domain serves an HTTP only Snap! IDE (see nginx.conf.d/extensions.conf),
-- so it is the one origin allowed over plain http.
domain_allowed['http://extensions.snap.berkeley.edu'] = true

-- Aliases for App Server Domains
-- By Default CORS is not needed on the same domain.
domain_allowed['snap-cloud.cs10.org'] = true
-- App Server Staging Domains
domain_allowed['snap-staging.cs10.org'] = true
domain_allowed['staging.snap.berkeley.edu'] = true
-- Snap! Mirrors
-- CONTACT: Snap! Team
domain_allowed['cs10.org'] = true
domain_allowed['bjc.edc.org'] = true
domain_allowed['web.media.mit.edu'] = true

-- ===========================================================
-- OFFICIALLY ENDORSED 3RD PARTY HOSTS
-- Each section of URLs should come with a brief description and a contact.

-- Snap4Arduino, and its Chromebook version
-- CONTACT:
domain_allowed['snap4arduino.rocks'] = true
domain_allowed['chrome-extension://bdmapaboflkhdmcgdpfooeeeadejodia'] = true
domain_allowed['chrome-extension://ghipaghphhpfncbokoobcjlapbnceipg'] = true

-- UC Berkeley Sites Things:
-- CONTACT: Michael Ball
domain_allowed['cbt-dev.berkeley.edu'] = true
domain_allowed['bjc.berkeley.edu'] = true
-- Snap! Research Projects
-- CONTACT: Thomas Price
domain_allowed['isnap.csc.ncsu.edu'] = true
domain_allowed['eliza.csc.ncsu.edu'] = true
domain_allowed['arena.csc.ncsu.edu'] = true
domain_allowed['snapapps.fi.ncsu.edu'] = true
-- CONTACT Saminur Islam <sislam8@ncsu.edu>, Tiffany Barnes <tmbarnes@ncsu.edu>, Veronica Catete <vmcatete@ncsu.edu>, Ally Limke <anlimke@ncsu.edu>
domain_allowed['lin-class17.csc.ncsu.edu'] = true

-- CONTACT: Ken Khan
domain_allowed['ecraft2learn.github.io'] = true
-- CONTACT:
domain_allowed['microworld.edc.org'] = true

-- SoundScope Sites
-- CONTACT: Glenn Bull <>
domain_allowed['soundscope-website-beta.s3.amazonaws.com'] = true
domain_allowed['soundscope-website.web.app'] = true
domain_allowed['tunescope.org'] = true
domain_allowed['beta.tunescope.org'] = true
domain_allowed['soundscope-website.firebaseapp.com'] = true
domain_allowed['tune-scope.web.app'] = true
domain_allowed['tune-scope.firebaseapp.com'] = true
domain_allowed['alpha-tunescope.web.app'] = true
domain_allowed['alpha-tunescope.firebaseapp.com'] = true
domain_allowed['alpha.tunescope.org'] = true
-- CONTACT:
domain_allowed['www.maketolearn.org'] = true
-- TensorSnap Sites
-- CONTACT:
domain_allowed['tensor-snap.web.app'] = true
domain_allowed['tensor-snap.firebaseapp.com'] = true


-- CONTACT: Tony Gordon <>
domain_allowed['snap.techlit.org'] = true
domain_allowed['bjc.techlit.org'] = true

-- CONTACT:
domain_allowed['amazingrobots.net'] = true
-- CONTACT: Bernat
domain_allowed['microblocks.fun'] = true

-- StudyGiggle
-- CONTACT: Ben S <bfrstudios.apps@gmail.com>
domain_allowed['studygiggle.onrender.com'] = true

-- Development
-- CONTACT: Snap! Team
domain_allowed['jmoenig.github.io'] = true
-- Michael's Website for testing
domain_allowed['mball.co'] = true
domain_allowed['snap.mball.co'] = true

local origin_allowed = {}
for entry in pairs(domain_allowed) do
    if entry:find('://', 1, true) then
        origin_allowed[entry] = true
    else
        origin_allowed['https://' .. entry] = true
    end
end

return origin_allowed
