# Changelog

## [0.7.2](https://github.com/jonwilkey/ptt/compare/server-v0.7.1...server-v0.7.2) (2026-12-19)


### Bug Fixes

* **deps:** update module github.com/coder/websocket to v1.8.17 ([#260](https://github.com/jonwilkey/ptt/issues/260)) ([7fdd3eb](https://github.com/jonwilkey/ptt/commit/7fdd3eb6ec0a911b50750f33ad794fe33a1620d9))

## [0.7.1](https://github.com/jonwilkey/ptt/compare/server-v0.7.0...server-v0.7.1) (2026-12-15)


### Bug Fixes

* **deps:** update module google.golang.org/api to v0.319.0 ([#234](https://github.com/jonwilkey/ptt/issues/234)) ([18a1800](https://github.com/jonwilkey/ptt/commit/18a18005c0e64657f7262dbbc21baaee8262e314))

## [0.7.0](https://github.com/jonwilkey/ptt/compare/server-v0.6.4...server-v0.7.0) (2026-12-14)


### Features

* **server:** accept a page's kind on create (ADR 0022) ([#220](https://github.com/jonwilkey/ptt/issues/220)) ([33880d6](https://github.com/jonwilkey/ptt/commit/33880d64db0af9c2f12c670d5b4bade8216d86db))
* **server:** accept roster format 2 with phone numbers (ADR 0023) ([#219](https://github.com/jonwilkey/ptt/issues/219)) ([a0a5b7f](https://github.com/jonwilkey/ptt/commit/a0a5b7f1c5dc0d77d6930da1125667f59dacaee8))
* **server:** end a call or text page on its first answer (ADR 0022) ([#222](https://github.com/jonwilkey/ptt/issues/222)) ([0f30e74](https://github.com/jonwilkey/ptt/commit/0f30e7492b765e01d122a275f37f57c154331d05))

## [0.6.4](https://github.com/jonwilkey/ptt/compare/server-v0.6.3...server-v0.6.4) (2026-12-12)


### Bug Fixes

* **deps:** update module google.golang.org/api to v0.318.0 ([#200](https://github.com/jonwilkey/ptt/issues/200)) ([2dfbb46](https://github.com/jonwilkey/ptt/commit/2dfbb46eee15087868b4b22ed9ded8cdc995670f))

## [0.6.3](https://github.com/jonwilkey/ptt/compare/server-v0.6.2...server-v0.6.3) (2026-12-12)


### Bug Fixes

* **server:** Go 1.27.5 and golang.org/x/net v0.64.0 for govulncheck ([#213](https://github.com/jonwilkey/ptt/issues/213)) ([d2c71da](https://github.com/jonwilkey/ptt/commit/d2c71dab32d72a9100e69c3b11953483b0cea27f))

## [0.6.2](https://github.com/jonwilkey/ptt/compare/server-v0.6.1...server-v0.6.2) (2026-12-07)


### Bug Fixes

* **deps:** update module github.com/coder/websocket to v1.8.16 ([#186](https://github.com/jonwilkey/ptt/issues/186)) ([05d2ffb](https://github.com/jonwilkey/ptt/commit/05d2ffb25e1587d2277fc231633162697060b7ae))

## [0.6.1](https://github.com/jonwilkey/ptt/compare/server-v0.6.0...server-v0.6.1) (2026-12-02)


### Bug Fixes

* **deps:** update module firebase.google.com/go/v4 to v4.23.0 ([#155](https://github.com/jonwilkey/ptt/issues/155)) ([9aa3092](https://github.com/jonwilkey/ptt/commit/9aa30923dd28f7d743d4fc434a9602fc3d3552ec))
* **deps:** update module github.com/pressly/goose/v3 to v3.30.2 ([#156](https://github.com/jonwilkey/ptt/issues/156)) ([06cbbe7](https://github.com/jonwilkey/ptt/commit/06cbbe7b79cb047921ba2865247806adc0493fc1))
* **deps:** update module google.golang.org/api to v0.317.0 ([#157](https://github.com/jonwilkey/ptt/issues/157)) ([af817dd](https://github.com/jonwilkey/ptt/commit/af817dd833737bfbd2f1678bc5596715f9f70f81))
* **deps:** update module modernc.org/sqlite to v1.64.0 ([#158](https://github.com/jonwilkey/ptt/issues/158)) ([1409163](https://github.com/jonwilkey/ptt/commit/1409163cb766d3a009af6653056a63e2697765a0))

## [0.6.0](https://github.com/jonwilkey/ptt/compare/server-v0.5.2...server-v0.6.0) (2026-11-30)


### Code Refactoring

* **server:** drop talk protocol 1 (ADR 0016) ([#111](https://github.com/jonwilkey/ptt/issues/111)) ([95915e7](https://github.com/jonwilkey/ptt/commit/95915e7f2dac6cff8e99b51e1cc0c083e8ab6da5))

## [0.5.2](https://github.com/jonwilkey/ptt/compare/server-v0.5.1...server-v0.5.2) (2026-11-28)


### Bug Fixes

* **server:** Go 1.27.4 for GO-2026-6859 (net/http) ([#83](https://github.com/jonwilkey/ptt/issues/83)) ([7c8c1bf](https://github.com/jonwilkey/ptt/commit/7c8c1bf5a835cb83f4d56fc19302e707b5fc4507))

## [0.5.1](https://github.com/jonwilkey/ptt/compare/server-v0.5.0...server-v0.5.1) (2026-11-04)


### Documentation

* **server:** note that deploys use the release tag's inventory for the ping key ([#80](https://github.com/jonwilkey/ptt/issues/80)) ([06957a7](https://github.com/jonwilkey/ptt/commit/06957a7d3c2a4d463205b6d0f6a582d97dbd0d85))

## [0.5.0](https://github.com/jonwilkey/ptt/compare/server-v0.4.0...server-v0.5.0) (2026-11-02)


### Features

* **ci:** automatic deploy rollback and rollback drill ([#68](https://github.com/jonwilkey/ptt/issues/68)) ([c5937d9](https://github.com/jonwilkey/ptt/commit/c5937d9647ea0fe9f545893950fae64193808693))
* **server:** app update endpoints and admin snapshot ([#65](https://github.com/jonwilkey/ptt/issues/65)) ([c12d2df](https://github.com/jonwilkey/ptt/commit/c12d2df0e4b003eaf80423daed548c91b9d8afdc))
* **server:** healthchecks monitoring, check_in and phone heartbeat ([#63](https://github.com/jonwilkey/ptt/issues/63)) ([5e030c6](https://github.com/jonwilkey/ptt/commit/5e030c67b92c7964cc1a3d5bdafbb939a4652a38))

## [0.4.0](https://github.com/jonwilkey/ptt/compare/server-v0.3.0...server-v0.4.0) (2026-11-02)


### Features

* **server:** protocol 2 negotiation and sender key recovery ([#52](https://github.com/jonwilkey/ptt/issues/52)) ([8a694cb](https://github.com/jonwilkey/ptt/commit/8a694cbd41d5483991a5f1c5fcbe291ed8782196))
* **server:** talker resume ([#55](https://github.com/jonwilkey/ptt/issues/55)) ([06a2e6f](https://github.com/jonwilkey/ptt/commit/06a2e6fd046d7449b95b621db5db17bd4cc393bc))
* **server:** transmission buffer, heard, listener gap and clip replay ([#54](https://github.com/jonwilkey/ptt/issues/54)) ([d1f27df](https://github.com/jonwilkey/ptt/commit/d1f27df72815c6ad2e99c61e4795adfb8e53e1ba))

## [0.3.0](https://github.com/jonwilkey/ptt/compare/server-v0.2.0...server-v0.3.0) (2026-11-02)


### Features

* **server:** floor control and audio relay ([#42](https://github.com/jonwilkey/ptt/issues/42)) ([8afc4ef](https://github.com/jonwilkey/ptt/commit/8afc4ef576a77d018eb9d975e03764ff169fa447))
* **server:** WebSocket sessions for live talk ([#40](https://github.com/jonwilkey/ptt/issues/40)) ([22f5998](https://github.com/jonwilkey/ptt/commit/22f599836f87535bc9ad459ace7cd40aae7e9996))

## [0.2.0](https://github.com/jonwilkey/ptt/compare/server-v0.1.0...server-v0.2.0) (2026-10-28)


### Features

* **android:** crypto package with shared protocol test vectors ([#21](https://github.com/jonwilkey/ptt/issues/21)) ([f9464ae](https://github.com/jonwilkey/ptt/commit/f9464ae7af7a89e3596d2a614ae132685a8d96c1))
* **android:** enrollment, bootstrap roster, and roster sync ([#23](https://github.com/jonwilkey/ptt/issues/23)) ([9a1244a](https://github.com/jonwilkey/ptt/commit/9a1244a0601f03de3414a5f03d975684e39dfbc4))
* **server:** admin bootstrap, devices, and revoke commands ([#13](https://github.com/jonwilkey/ptt/issues/13)) ([595d179](https://github.com/jonwilkey/ptt/commit/595d17903b39afbec6b9af8000b7bc55e985045c))
* **server:** device auth and enrollment API ([#15](https://github.com/jonwilkey/ptt/issues/15)) ([0e7f357](https://github.com/jonwilkey/ptt/commit/0e7f357ea54b26fd9f2deff2c377f7e5dd06e147))
* **server:** FCM sender, roster push, and admin test-push ([#17](https://github.com/jonwilkey/ptt/issues/17)) ([d9b4009](https://github.com/jonwilkey/ptt/commit/d9b4009cb61a58345a9a2d679e995379872c8eef))
* **server:** pages API and page lifecycle ([#18](https://github.com/jonwilkey/ptt/issues/18)) ([3bdada4](https://github.com/jonwilkey/ptt/commit/3bdada4f00f4b856f4c12ae9f09917fccc151f3c))
* **server:** signed family roster endpoints ([#16](https://github.com/jonwilkey/ptt/issues/16)) ([1a1a235](https://github.com/jonwilkey/ptt/commit/1a1a2356d56b8cffcaa5ad7044af23960e9b41a8))


### Bug Fixes

* **deps:** raise guava and go-jose past high-severity advisories ([#28](https://github.com/jonwilkey/ptt/issues/28)) ([f6cd5f8](https://github.com/jonwilkey/ptt/commit/f6cd5f839832fca482bcd847bfb367286af785a8))

## 0.1.0 (2026-10-25)


### Features

* **server:** pttd skeleton, container image, and ci workflow ([#1](https://github.com/jonwilkey/ptt/issues/1)) ([ad382b4](https://github.com/jonwilkey/ptt/commit/ad382b43defbf84b60b1ce871e3e8ed136b340d5))
