# Baten Kaitos: Eternal Wings and the Lost Ocean (`0100C07018CA6001`)

Program 1 of [Baten Kaitos I & II HD Remaster](../0100C07018CA6000/README.md), update 1.0.3. Its RomFS holds the Baten Kaitos I assets and its own Unity shader variants. A profile from upstream NXNative (`1a759cef1`; MIT): the results in this note are upstream's. Not run on NX 18 yet.

## On NX 18

- Build it from your legally owned and acquired copy of this exact build: 1.0.3 (`v196608`, `main` `a16bea3a…`); no other version is registered.
- No shader tables are committed: each build takes them from its own shader split (`tables_from split`) and checks the prewarm list against that map.
- iPhone and iPad: untested on NX 18. Check the log's `[mem] guest memory` line and the footprint first.

With the 1 GiB application pool, the Mac address-region check reached alias +2.27 GiB in the first 15 seconds of `nnMain`. The Mac run reached Kalas's conversation with Larikush in the first room after the intro and name entry. See the collection note for the shared settings and build command.
