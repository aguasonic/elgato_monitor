# NOTES

- To edit ANY file, use small, localized git diffs or line replacement tools rather than outputting the whole block. NO MORE TRUNCATED EDITS.

- There is no "timeout" utility in MacOS.

- FFmpeg videotoolbox reference code has been posted to resources/ffmpeg_videotoolbox

- Git is available to push and pop intermediate results.

- Executable code or scripts are not allowed to be invoked if residing in the /tmp directory - therefore, use the directory /Volumes/RFS/temp/mark for staging or intermediate results.

- NO GLOBAL EDITS ( do NOT use multi_edit )  -- this often fails. Use TAGS and search_replace for surgical precision.

- NEVER commit work without validating against running binary ( remove any previous running processes, invoke binary for 30 seconds, send SIGINT after 10 seconds ).

- Always kill any prior invocations of the application binary ( 'elgato_monitor' ) before proceeding with a test. One of the issues being encountered is "hanging on shutdown", so this happens quite often.

- Commit each stage when it can be successfully compiled AND VALIDATED against running binary ( passes "smoke test" )..

- DO NOT send SIGINT to the shell wrapper -- send signals to the actual binary.

- Consider new resources describing OBS Studio solution using videotoolbox at resources/obs_studio

- Consider new resources describing the use of VideoToolbox ( examples in Swift ) at skills/videotoolbox

- Apple Developers reference at https://developer.apple.com/documentation/VideoToolbox


