const Shape = struct {
    fn neoSize() u32 {
        return 2;
    }
    pub fn size() u32 {
        return 1;
    }
};

fn pick() u32 {
    return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size();
}

// hint
//
// -    fn neoSize() u32 {
// +    pub fn neoSize() u32 {
