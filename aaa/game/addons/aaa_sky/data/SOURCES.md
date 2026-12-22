# The night sky's data

Made by `sources/sky/make_night.py` (downloads, reduces) and `sources/sky/make_night.gd` (packs as Godot Images).

- `stars.res`: 41,411 stars down to magnitude 8.5, from `stars.8.json` of d3-celestial by Olaf Frohn (BSD 3-Clause,
  Copyright (c) 2015, Olaf Frohn; https://github.com/ofrohn/d3-celestial), which takes them from XHIP: An Extended Hipparcos
  Compilation, Anderson E., Francis C. (2012), VizieR V/137D. Right ascension, declination, magnitude and B-V a star.
- `milky_way.res`: how many stars Gaia counted in each spot of the sky (1.8 billion, data release 3), turned into the
  brightness of the ones too faint to see. The specks between magnitude 8 and 11 that the shader scatters through it stand at
  made-up places. This work has made use of data from the European Space Agency (ESA) mission
  Gaia (https://www.cosmos.esa.int/gaia), processed by the Gaia Data Processing and Analysis Consortium (DPAC). The
  counts come with the HATS copy of the catalogue at STScI (https://stpubdata.s3.amazonaws.com/gaia/gaia_dr3/).
- `moon.res`: the Moon's whole ground, from the LROC WAC Global Morphologic Map (NASA/GSFC/Arizona State University, by
  way of USGS Astrogeology; public domain).

The d3-celestial licence asks for its text wherever its data goes:

> Copyright (c) 2015, Olaf Frohn
> All rights reserved.
> 
> Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:
> 
> 1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
> 
> 2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.
> 
> 3. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.
> 
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.