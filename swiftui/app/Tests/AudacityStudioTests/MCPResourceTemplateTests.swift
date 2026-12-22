import XCTest
@testable import AudacityStudio

final class MCPResourceTemplateTests: XCTestCase {
    func testSimpleExpansionPercentEncodesPathComponent() throws {
        let template = try MCPResourceTemplate("files/{path}")
        XCTAssertEqual(template.variables, ["path"])
        XCTAssertEqual(try template.expand(["path": "a/b c"]), "files/a%2Fb%20c")
    }

    func testReservedExpansionPreservesReservedChars() throws {
        let template = try MCPResourceTemplate("{+path}/here")
        XCTAssertEqual(try template.expand(["path": "/foo/bar?x=1"]), "/foo/bar?x=1/here")
    }

    func testFragmentDotPathAndParamExpansions() throws {
        XCTAssertEqual(try MCPResourceTemplate("{#frag}").expand(["frag": "a b"]), "#a%20b")
        XCTAssertEqual(try MCPResourceTemplate("x{.ext}").expand(["ext": "mp3"]), "x.mp3")
        XCTAssertEqual(try MCPResourceTemplate("{/a,b}").expand(["a": "x", "b": "y"]), "/x/y")
        XCTAssertEqual(try MCPResourceTemplate("{;x,y}").expand(["x": "1", "y": ""]), ";x=1;y")
    }

    func testQueryAndContinuationOmitUndefinedValues() throws {
        XCTAssertEqual(try MCPResourceTemplate("{?x,y}").expand(["x": "a b"]), "?x=a%20b")
        XCTAssertEqual(try MCPResourceTemplate("{?x,y}").expand(["x": "1", "y": "2"]), "?x=1&y=2")
        XCTAssertEqual(try MCPResourceTemplate("{&x}").expand(["x": "1"]), "&x=1")
        XCTAssertEqual(try MCPResourceTemplate("{?x}").expand([:]), "")
    }

    func testUnicodeRepeatedVariablesAndPrefix() throws {
        let repeated = try MCPResourceTemplate("{x}/{x}")
        XCTAssertEqual(repeated.variables, ["x"])
        XCTAssertEqual(try repeated.expand(["x": "♥"]), "%E2%99%A5/%E2%99%A5")
        XCTAssertEqual(try MCPResourceTemplate("{x}").expand(["x": "café"]), "caf%C3%A9")
        XCTAssertEqual(try MCPResourceTemplate("{x:3}").expand(["x": "foobar"]), "foo")
        let ordered = try MCPResourceTemplate("/f/{b}/{a}/{b}")
        XCTAssertEqual(ordered.variables, ["b", "a"])
    }

    func testMalformedExpressionsThrowUsefulErrors() {
        for bad in ["{unclosed", "stray}", "{}", "{?}", "{x,,y}", "{x:0}", "{x:abc}", "{x y}", "{x|y}"] {
            XCTAssertThrowsError(try MCPResourceTemplate(bad), "template should reject: \(bad)") { error in
                XCTAssertNotNil((error as? MCPResourceTemplateError)?.errorDescription)
            }
        }
    }
}
