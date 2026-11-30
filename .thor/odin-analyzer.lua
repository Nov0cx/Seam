return {
    collections = {
        { name = "seam", path = "." },
    },
    enable_completion = true,
    enable_document_symbols = true,
    enable_hover = true,
    enable_references = true,
    enable_rename = true,
    diagnostics = {
        ["vet/style"] = "warning",
        ["vet/tabs"] = "warning",
        ["mem/leak"] = "hint",
    },
}
