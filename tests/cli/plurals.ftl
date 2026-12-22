files =
    { $n ->
        [one] One file
        [few] A few files
       *[other] { $n } files
    }
place =
    { NUMBER($n, type: "ordinal") ->
        [one] { $n }st
        [two] { $n }nd
        [few] { $n }rd
       *[other] { $n }th
    }
gender =
    { $g ->
        [masculine] his
       *[other] their
    }
