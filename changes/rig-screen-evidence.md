### Fixed
- The device rig verifies MAIN's type gap and SCENES' cursor edges and compares device calls with independent stub redraws (#1377, #1380).
- The device rig requires its marked control, readable comparison counts, the required pages, and measurements tied to those frames (#1446–#1449).
- Screen redraws retain SEQ's chain status and keep their Lua test data private. The judge checks for ink in MAIN's gap and rejects impossible region counts (#1475–#1478).
