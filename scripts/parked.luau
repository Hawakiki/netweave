--[[
	Not a test: the file `scripts/check.ps1` tests itself with.

	Its main thread yields and nothing resumes it. lune 0.10.5 ends such a process with exit 0 and no
	word (measured), so a runtime file that parks part-way — a handler waiting on a signal that never
	fires — used to be a green step with its FAIL lines above it. `check.ps1` runs this file through
	the same judgement as every runtime step, and its `check/parked` step is green only while that
	judgement calls this one red.
]]

print("FAIL  an assertion that failed before the park")

coroutine.yield()

print("OK      parked")
