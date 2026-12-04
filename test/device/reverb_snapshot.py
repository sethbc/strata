"""Matron ownership of the shared Section 4/16 parameter snapshot."""
import hashlib
import json
import os
import re
import socket
import uuid

import norns
import section4


# A Section 4 transaction and a Section 16 capture both exclude the other
# through rig_owner4. Keep the actual tables and script identity with the
# resumable parameter setter so a replaced snapshot can never be restored.
OWNER = """
local function owned(k)
  assert(k and rig_owner4 == k.token and not rig_restore4 and not rig_undo_setup4
    and k.state == rig.state() and k.values == rig_kept4 and k.centers == rig_kept4_centers,
    "different reverb parameter snapshot")
  return k
end
"""
RESTORE = OWNER + """
local function put(k)
  owned(k)
  local count = k.restore()
  assert(count == k.count, "incomplete reverb parameter restore")
  rig_restored16 = {token=k.token, count=count}
  rig_owner4, rig_snapshot16 = nil, nil
end
"""


def keep_parameters(rig, globals_):
    token = uuid.uuid4().hex
    scope = hashlib.sha256(json.dumps([socket.gethostname(), rig.host, os.path.realpath(rig.out)]).encode()).hexdigest()
    marker = "rig-kept16-" + token
    globals_lua = ", ".join('["%s"] = true' % key for key in globals_)
    command = RESTORE + '''
local scope, token = "%s", "%s"
if rig_snapshot16 then
  local k = owned(rig_snapshot16)
  assert(k.retry and k.scope == scope, "a different or live reverb capture owns the snapshot")
  put(k)
end
assert(not rig_kept4 and not rig_kept4_centers and not rig_undo_setup4, "unknown parameter snapshot")
''' % (scope, token) + section4.KEEP % globals_lua + section4.PARAM_RESTORER + '''
rig_owner4 = token
rig_snapshot16 = {token=token, scope=scope, state=rig.state(), values=rig_kept4, centers=rig_kept4_centers,
  count=n, restore=restorer(rig_kept4, rig_kept4_centers)}
print("rig-kept16-" .. token .. " " .. n)
'''
    reply = rig.device.lua(command, wait=5, until=marker)
    counts = re.findall(r"^\s*" + marker + r" ([1-9][0-9]*)\s*$", reply, re.MULTILINE)
    if len(counts) != 1:
        raise RuntimeError("the params were not kept: %r" % reply[-200:])
    return {"token": token, "count": int(counts[0])}


def stop(rig, snapshot):
    rig.report(OWNER + 'assert(owned(rig_snapshot16).token == "%s", "different reverb capture"); '
               'params:set("reverb_freeze", 0); rig.stop_all(); rig.status()' % snapshot["token"], "status")


def put(rig, snapshot):
    token, count = snapshot["token"], snapshot["count"]
    receipt = uuid.uuid4().hex
    marker = "rig-put-" + receipt
    command = RESTORE + '''
local token = "%s"
if rig_snapshot16 then
  assert(owned(rig_snapshot16).token == token, "different reverb capture")
  put(rig_snapshot16)
end
assert(rig_restored16 and rig_restored16.token == token, "reverb snapshot was not restored")
print("rig-put-" .. "%s" .. " " .. rig_restored16.count)
''' % (token, receipt)
    reply = rig.device.lua(command, wait=10, until=marker)
    if [line.strip() for line in reply.splitlines()].count(marker + " " + str(count)) != 1:
        raise norns.RigError("no completed rig-put count for the saved parameters")


def allow_retry(rig, snapshot):
    # Only the former owner can authorize a later invocation after an
    # unsuccessful PUT. A lost success reply already retired the snapshot.
    token = snapshot["token"]
    marker = "reverb-retry-" + token
    rig.report(OWNER + '''
local token = "%s"
if rig_snapshot16 then
  local k = owned(rig_snapshot16)
  assert(k.token == token, "different reverb capture")
  k.retry = true
else
  assert(rig_restored16 and rig_restored16.token == token, "unknown reverb capture")
end
rig.say("reverb-retry-" .. token, {})
''' % token, marker)
