import XCTest
@testable import CocoCashuCore

/// NUT-02 keyset IDs of version 01, and which ID versions the wallet accepts.
final class KeysetIdTests: XCTestCase {

    /// The sat keyset of https://testnut.cashu.space as served on 2026-12-20:
    /// 32 keys, unit sat, input_fee_ppk 100, no expiry. The spec's test file
    /// has no version-01 vector, so a real keyset stands in for one. The same
    /// derivation also reproduced the live IDs of cashu.cz (64 keys, no fee)
    /// and mint.minibits.cash that day.
    private let id = "017bc604aaa08e9b58804bdd552286f15d75ebdaa3d1bccc2a52fc7406b4040fda"
    private let keys: [String: String] = [
        "1": "02ad8c30cbdeba49737010f7cd86a0471a6aa02aeae4574394c1b1e2ab246db487",
        "2": "02f043fe775e98960821a3325d8429c5d9e768ea4dc739f751b98e3076e2d75f80",
        "4": "037289e9154e954088718ae761ecc6a34220dba1f9fef25e238f845aa2840d7211",
        "8": "02d45c40d68127be3b627defa66637d6b02e58866ef2c91dfae5ca342238b56d8c",
        "16": "030e49b6c44cc5f9e5e806f1d0466e4affc5488a5138956dbc07d97a093af35c69",
        "32": "02ac8eb8f2311593ef8b7ceda7722d6a18f9c4d9a5fec360455039e6484fe3c4d4",
        "64": "02a7d9958ffff7b4cc016dd02da2b4ed7ba255bd3dd4cb2134469d862bd7666def",
        "128": "0213a741221e91f0434bd6ca0d1f7436fca51da744b8ca9840c510d17bf103d79f",
        "256": "0377ff119a757ad340407b2ca79ae3baf1ce24c4bf8d516d5a3b54351e771edaf4",
        "512": "02f45cfb804dddf744ee7b8f070836590c447d55691a51dcf23bae7f709feb7f2f",
        "1024": "02289ebd5bbe58da44e097786c4e3a6c2a3f275e779fd8fe996cd13c651c9a46dc",
        "2048": "025c4eaa4dc5bf2bbf566d7db102d203abff98f96adf8a2a7553dea6f8d507055f",
        "4096": "0259d8a88800fc8f68b6406b28def7888d8256e0eef4d877263110ecc8333ad3f2",
        "8192": "02278f68bc0c115892c79401504e5c89eafe3f8a4b45c57ab7b8a209947f135df7",
        "16384": "039011d0c5055510d6706ddf6498e61aed8b570e0ebf97b4ec9ad7f58500f729a1",
        "32768": "03c85c8c7a74b6b2e7ec909d4937b28d98aa36555de33b0724af6d1410968b8fe6",
        "65536": "022897201a1bfd411f43a1cf76d98b3f420260592a3d2e0eff378cc13930b0e684",
        "131072": "0305c2f53b6c5aef1a517e46cd614956a998981db77662fb479a838fc43f9e7692",
        "262144": "03fd2087836fd234096a438564149a583c25f9d02015a642998489310f2f345cb6",
        "524288": "031525825cfc5e18c27821aa8e7713c6b28367d6f2be4bec906b182fc135972522",
        "1048576": "034c2c568cda5e78b402d2c34edffa8ba79ce8944e480c2fb18e5978073dcab8f7",
        "2097152": "02e0ec5e02821b8851db8dd29d7c4f52d45c5ac1f950c541fddeddfcbdaebe4f56",
        "4194304": "03d29bdf315a713681949894f328bde1f7e74e05552a788c018356afe235f2ef70",
        "8388608": "02506b91f09dc2053cfbe3b77af3d4b0bbc9f7f4859bc18fd13c4935ea892d6c50",
        "16777216": "02c2c3c5500f9ee3d3a66fac3eeb735f077fa862a99cab394998ca7d0de834c34a",
        "33554432": "0370c0d9c61df34545cc7dc426ab25168dfd033d901edc3311d012bf933a6b51fa",
        "67108864": "02d8df3ae19f2d05b4e0f4c3d289be4e2a401b32fb8da0ab924d95c50f9e66d9fb",
        "134217728": "032ca82edd378fb2267707b1f66865697bbb59f8855ce8808490e17846d7f7f41a",
        "268435456": "03245f6afb88922ae41230f0af3b0c97c788ea23809b31677ada0ee75217981d41",
        "536870912": "02091457cbbd1a05233359c8e7288634650990a6d1cb1dd3d06655937bb65cd918",
        "1073741824": "02537f2da3e2afda8f4aa7d518a11bdc94b4340de2326a1ceb438a779804305ff8",
        "2147483648": "03ae4485030d1678a9289dfdce50deb2548ba8e243e16f5a66a8c8cbe34f7edd9c"
    ]

    func testVersion01IdOfARealKeyset() throws {
        XCTAssertEqual(Keyset.deriveV01Id(rawKeys: keys, unit: "sat", inputFeePPK: 100, finalExpiry: nil), id)
        XCTAssertNoThrow(try Keyset.verifyId(id, rawKeys: keys, unit: "sat", inputFeePPK: 100, finalExpiry: nil))
        // Upper-case hex and unit are the same keyset.
        let upper = keys.mapValues { key in key.uppercased() }
        XCTAssertEqual(Keyset.deriveV01Id(rawKeys: upper, unit: "SAT", inputFeePPK: 100, finalExpiry: 0), id)
    }

    /// The ID commits to more than the keys: a mint cannot keep the ID and
    /// change the fee rate, the unit, the expiry or one key.
    func testVersion01IdCoversFeeUnitExpiryAndEveryKey() throws {
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: keys, unit: "sat", inputFeePPK: 0, finalExpiry: nil))
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: keys, unit: "sat", inputFeePPK: 200, finalExpiry: nil))
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: keys, unit: "usd", inputFeePPK: 100, finalExpiry: nil))
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: keys, unit: "sat", inputFeePPK: 100, finalExpiry: 1_896_187_313))

        var swapped = keys
        swapped["1"] = keys["2"]
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: swapped, unit: "sat", inputFeePPK: 100, finalExpiry: nil))
        var fewer = keys
        fewer["1"] = nil
        XCTAssertThrowsError(try Keyset.verifyId(id, rawKeys: fewer, unit: "sat", inputFeePPK: 100, finalExpiry: nil))
    }

    func testOnlyVersions00And01AreAccepted() {
        XCTAssertTrue(Keyset.isSupportedId("009a1f293253e41e"))
        XCTAssertTrue(Keyset.isSupportedId(id))
        XCTAssertTrue(Keyset.isSupportedId(id.uppercased()))
        // Version 02 (keys on another curve), a base64 ID of an old mint, and
        // IDs of the wrong length.
        XCTAssertFalse(Keyset.isSupportedId("022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701"))
        XCTAssertFalse(Keyset.isSupportedId("I2yN+iRYfkzT"))
        XCTAssertFalse(Keyset.isSupportedId("009a1f29"))
        XCTAssertFalse(Keyset.isSupportedId("01" + String(repeating: "a", count: 62)))
        XCTAssertFalse(Keyset.isSupportedId(""))

        XCTAssertThrowsError(try Keyset.verifyId("022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701",
                                                 rawKeys: keys, unit: "sat", inputFeePPK: 100, finalExpiry: nil))
    }

    /// A mint offering a keyset this wallet cannot check next to one it can:
    /// the usable one is chosen, even if the other is listed first and active.
    func testUnsupportedKeysetIsNotChosen() {
        let v02 = "022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701"
        XCTAssertEqual(Keyset.chooseSatKeyset([(v02, "sat", true), (id, "sat", true)]), 1)
        XCTAssertNil(Keyset.chooseSatKeyset([(v02, "sat", true)]))
    }
}
