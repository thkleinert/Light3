# Changelog

## [1.4.0](https://github.com/thkleinert/Light3/compare/v1.3.1...v1.4.0) (2026-12-25)


### Features

* re-encode videos with avconvert and record their size in order.json ([#39](https://github.com/thkleinert/Light3/issues/39)) ([8401199](https://github.com/thkleinert/Light3/commit/84011993218db156061885595357e5829e2c14b0))

## [1.3.1](https://github.com/thkleinert/Light3/compare/v1.3.0...v1.3.1) (2026-08-22)


### Bug Fixes

* let the manifest follow a renamed collection ([#38](https://github.com/thkleinert/Light3/issues/38)) ([cc4ba65](https://github.com/thkleinert/Light3/commit/cc4ba65c326eeea47961699b3cef03e9f7da06d1))
* point the README at the moved assets ([#36](https://github.com/thkleinert/Light3/issues/36)) ([9dad219](https://github.com/thkleinert/Light3/commit/9dad219eb60888aa6553ed3b6f4199017d29c5ff))

## [1.3.0](https://github.com/thkleinert/Light3/compare/v1.2.3...v1.3.0) (2026-08-21)


### Features

* optional flat storage with a decoupled manifest path ([#30](https://github.com/thkleinert/Light3/issues/30)) ([9c4624c](https://github.com/thkleinert/Light3/commit/9c4624cdb43e706c864e3385dad252dc25f27af6))

## [1.2.3](https://github.com/thkleinert/Light3/compare/v1.2.2...v1.2.3) (2026-08-20)


### Bug Fixes

* attach the plugin zip to releases again ([#26](https://github.com/thkleinert/Light3/issues/26)) ([8727801](https://github.com/thkleinert/Light3/commit/87278019974e6fc92f0aba06b573a261428306a3))
* upload the release asset by tag instead of by GITHUB_REF ([#28](https://github.com/thkleinert/Light3/issues/28)) ([6addea6](https://github.com/thkleinert/Light3/commit/6addea63f7a193f066d74754987bae921daf21bb))

## [1.2.2](https://github.com/thkleinert/Light3/compare/v1.2.1...v1.2.2) (2026-08-20)


### Bug Fixes

* only call deletedCallback and update order.json after confirmed S3 delete ([#23](https://github.com/thkleinert/Light3/issues/23)) ([acb4aad](https://github.com/thkleinert/Light3/commit/acb4aadfe307e5baaf11af89d779bca731373520))
* order.json sort order and deletion crash ([#21](https://github.com/thkleinert/Light3/issues/21)) ([f2ef1f5](https://github.com/thkleinert/Light3/commit/f2ef1f5cb8a4013f74e1cc217fdaa68d13eb3754))
* read custom sort order from the remoteIdSequence argument ([#24](https://github.com/thkleinert/Light3/issues/24)) ([57ddcb7](https://github.com/thkleinert/Light3/commit/57ddcb7daed67a718d33e09c18100c272b248789))

## [1.2.1](https://github.com/thkleinert/Light3/compare/v1.2.0...v1.2.1) (2026-05-11)


### Bug Fixes

* rebuild order.json from collection order on partial re-publish ([#19](https://github.com/thkleinert/Light3/issues/19)) ([9bc73b2](https://github.com/thkleinert/Light3/commit/9bc73b2a5b88050a1676460bd1d8b244b2ad59fe))

## [1.2.0](https://github.com/thkleinert/Light3/compare/v1.1.0...v1.2.0) (2026-05-05)


### Features

* add GitHub Pages landing page ([2a5cbd5](https://github.com/thkleinert/Light3/commit/2a5cbd5746355435d1f4603c3d7623b1d513337f))
* add landing page and clean up repo ([#10](https://github.com/thkleinert/Light3/issues/10)) ([d4622cc](https://github.com/thkleinert/Light3/commit/d4622cc4579ccf52689d50c9de087b220a6041ad))
* add Light3 logo mark, use in nav and as Lightroom plugin icon ([beb5e31](https://github.com/thkleinert/Light3/commit/beb5e31887b740a6dd88262e57c73874aecb8a07))
* disclose AI/vibe-coded nature on landing page ([d53b1c5](https://github.com/thkleinert/Light3/commit/d53b1c5bd310622329d4676e4bc4036b20c0a4cc))
* emphasise static site / portfolio use case on landing page ([f0e988b](https://github.com/thkleinert/Light3/commit/f0e988bdf38d2be2f1169eb0682ec815ce7c1c6e))
* enable video export via canExportVideo ([#12](https://github.com/thkleinert/Light3/issues/12)) ([cc07be0](https://github.com/thkleinert/Light3/commit/cc07be06c309a11fa400d3f23f823de03d5039b6))


### Bug Fixes

* write order.json for all sort orders ([#14](https://github.com/thkleinert/Light3/issues/14)) ([30ab594](https://github.com/thkleinert/Light3/commit/30ab59471f1889b2cfa0e77798b8975e994944c2))

## [1.1.0](https://github.com/thkleinert/Light3/compare/v1.0.0...v1.1.0) (2026-04-21)


### Features

* fix order.json ordering and add &lt;uuid&gt; naming token ([3423ecd](https://github.com/thkleinert/Light3/commit/3423ecd0d4bcf6d51dd97a01821fde465c7e452a))
* write order.json after each publish run ([b8fff79](https://github.com/thkleinert/Light3/commit/b8fff793a4c1db6179342482c73e86d6eb3eb4b6)), closes [#6](https://github.com/thkleinert/Light3/issues/6)

## 1.0.0 (2026-04-20)


### Features

* add Go signing helper and automated release pipeline ([138d1aa](https://github.com/thkleinert/Light3/commit/138d1aafb73ba0ce9d4a0e7974f5d555cabd3b7f))
