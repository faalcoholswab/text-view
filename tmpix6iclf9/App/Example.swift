// New heading
let s =  #"/* text */ \#(f("nested\(a /* outer /* nested */ comment */ + b)"))"#
let t = #"""
    // literal text
    """#
