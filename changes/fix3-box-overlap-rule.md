### Fixed
- Development: the screen stub's rule for outlines sharing one fill now gives the true reason (#1398). Cairo lights the union of overlapping outlines by the nonzero rule, except that where outlines touch or overlap it sometimes loses an edge. So the stub refuses outlines that touch or overlap in one fill, and stubs_test checks it against cairo's own pixels.
- SCENES: a header flash's letters with tails (g, j, p, q, y) no longer run into the cursor box when the cursor is on the right column's first slot (#1399). That box now starts a row lower.
