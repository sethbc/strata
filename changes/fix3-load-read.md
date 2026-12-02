### Fixed
- Loading a file into a buffer no longer drops audio (an xrun, an audible tick) while voices play on a Pi 4: the engine stages the file as one mono file a channel and reads each into its buffer with a plain read, instead of a channel-list read of a stereo file that made the server allocate a temporary of the whole slot at every load (#1388).
