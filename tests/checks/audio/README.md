# Audio checks

`busy_volumes.tscn` changes the volume of 200 sounds in every frame while 12 threads keep the processors busy. It must print OK and exit with 0:

    MALLOC_PERTURB_=165 godot --headless --path tests/checks/audio

`MALLOC_PERTURB_` makes the C library on Linux overwrite freed memory, so that reading it shows. An engine that frees the old volumes too early
crashes in `AudioServer::_mix_step()` in some of the runs. Several runs at the same time find it sooner.
