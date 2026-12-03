### Fixed

- The device rig sends multiline Lua to matron as one program, including reverb setup, readbacks and restoration. A failed driver load or rollback cannot borrow an earlier request’s completion.
- The reverb rig captures the PSET and live state together and restores the original pitch and buffer-position drift centers before checking active voices. An incomplete private readback restores the original scene marker.
