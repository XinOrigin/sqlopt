///|
/// Zero-dependency streaming SQL scanner and tokenizer supporting comments,
/// escaped strings/quoted identifiers, exact IEEE-754 floats, `INT32_MIN`, and
/// zero-allocation ASCII case-insensitive keyword dispatch.

///|
#derive(@debug.Debug, Eq)
pub(all) enum Token {
  Ident(String)
  Kw(String)
  IntLit(Int32)
  IntMinAbs
  FloatLit(Double)
  StrLit(String)
  Star
  Plus
  Minus
  Slash
  Percent
  Eq
  Ne
  Lt
  Le
  Gt
  Ge
  LParen
  RParen
  Comma
  Dot
  Semi
  Eof
}

///|
/// Unboxed `i32` internal token tag used directly by `Parser` without heap boxing.
priv enum TokKind {
  TokEof
  TokIdent
  TokStr
  TokInt
  TokIntMinAbs
  TokFloat
  TokStar
  TokPlus
  TokMinus
  TokSlash
  TokPercent
  TokEq
  TokNe
  TokLt
  TokLe
  TokGt
  TokGe
  TokLParen
  TokRParen
  TokComma
  TokDot
  TokSemi
  KwSelect
  KwWith
  KwUnion
  KwAll
  KwIntersect
  KwExcept
  KwFrom
  KwWhere
  KwAnd
  KwOr
  KwNot
  KwAs
  KwJoin
  KwNatural
  KwInner
  KwLeft
  KwRight
  KwFull
  KwOuter
  KwCross
  KwSemi
  KwAnti
  KwOn
  KwUsing
  KwGroup
  KwBy
  KwHaving
  KwOrder
  KwAsc
  KwDesc
  KwLimit
  KwOffset
  KwDistinct
  KwIn
  KwExists
  KwBetween
  KwIs
  KwNull
  KwTrue
  KwFalse
  KwLike
  KwCase
  KwWhen
  KwThen
  KwElse
  KwEnd
  KwCoalesce
  KwCount
  KwSum
  KwAvg
  KwMin
  KwMax
  KwCreate
  KwTable
  KwView
  KwInsert
  KwInto
  KwValues
  KwInt
  KwInteger
  KwBigint
  KwFloat
  KwDouble
  KwReal
  KwDecimal
  KwNumeric
  KwText
  KwVarchar
  KwChar
  KwString
  KwBool
  KwBoolean
  KwExplain
  KwAnalyze
}

///|
/// Single-pass streaming SQL lexer + recursive-descent parser cursor.
/// Keeping token state in flat scalar fields avoids `Array[Token]` and `Token` boxing
/// across all four MoonBit backends (`wasm-gc`, `wasm`, `js`, `native`).
priv struct Parser {
  input : String
  len : Int32
  mut pos : Int32
  mut tok : TokKind
  mut tok_start : Int32
  mut tok_end : Int32
  mut tok_int : Int32
  mut tok_flags : Int32 // bit 0: has ASCII upper; bit 3 (8): tok_str pre-materialized
  mut depth : Int32
  mut id0_start : Int32
  mut id0_len : Int32
  mut id1_start : Int32
  mut id1_len : Int32
  mut id_ring : Int32
  mut tok_str : String
  mut id0_str : String
  mut id1_str : String
  mut tok_float : Double
}

///|
fn Parser::new(input : String) -> Parser raise @types.SqlOptError {
  let p : Parser = {
    input,
    len: input.length(),
    pos: 0,
    tok: TokEof,
    tok_start: 0,
    tok_end: 0,
    tok_int: 0,
    tok_flags: 0,
    depth: 0,
    id0_start: 0,
    id0_len: -1,
    id1_start: 0,
    id1_len: -1,
    id_ring: 0,
    tok_str: "",
    id0_str: "",
    id1_str: "",
    tok_float: 0.0,
  }
  p.next_token()
  p
}

///|
fn pack2_lo(input : String, idx : Int32) -> Int32 {
  ((input.code_unit_at(idx).to_int() | 32) << 8) |
  (input.code_unit_at(idx + 1).to_int() | 32)
}

///|
fn pack3_lo(input : String, idx : Int32) -> Int32 {
  ((input.code_unit_at(idx).to_int() | 32) << 16) |
  ((input.code_unit_at(idx + 1).to_int() | 32) << 8) |
  (input.code_unit_at(idx + 2).to_int() | 32)
}

///|
fn pack4_lo(input : String, idx : Int32) -> Int32 {
  ((input.code_unit_at(idx).to_int() | 32) << 24) |
  ((input.code_unit_at(idx + 1).to_int() | 32) << 16) |
  ((input.code_unit_at(idx + 2).to_int() | 32) << 8) |
  (input.code_unit_at(idx + 3).to_int() | 32)
}

///|
/// Zero-allocation ASCII case-insensitive keyword classifier over `input[start..start+len]`.
/// Precondition: `2 <= len <= 9` and every code unit in `[start, start + len)` is ASCII `[A-Za-z]`.
fn match_keyword(input : String, start : Int32, len : Int32) -> TokKind {
  let b0 = input.code_unit_at(start).to_int() | 32
  match len {
    2 =>
      match b0 {
        97 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 115 {
            KwAs
          } else {
            TokIdent
          }
        98 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 121 {
            KwBy
          } else {
            TokIdent
          }
        105 =>
          match input.code_unit_at(start + 1).to_int() | 32 {
            110 => KwIn
            115 => KwIs
            _ => TokIdent
          }
        111 =>
          match input.code_unit_at(start + 1).to_int() | 32 {
            114 => KwOr
            110 => KwOn
            _ => TokIdent
          }
        _ => TokIdent
      }
    3 =>
      match b0 {
        97 =>
          match pack2_lo(input, start + 1) {
            0x6e64 => KwAnd
            0x7363 => KwAsc
            0x7667 => KwAvg
            0x6c6c => KwAll
            _ => TokIdent
          }
        101 =>
          if pack2_lo(input, start + 1) == 0x6e64 {
            KwEnd
          } else {
            TokIdent
          }
        105 =>
          if pack2_lo(input, start + 1) == 0x6e74 {
            KwInt
          } else {
            TokIdent
          }
        109 =>
          match pack2_lo(input, start + 1) {
            0x696e => KwMin
            0x6178 => KwMax
            _ => TokIdent
          }
        110 =>
          if pack2_lo(input, start + 1) == 0x6f74 {
            KwNot
          } else {
            TokIdent
          }
        115 =>
          if pack2_lo(input, start + 1) == 0x756d {
            KwSum
          } else {
            TokIdent
          }
        _ => TokIdent
      }
    4 =>
      match b0 {
        97 =>
          if pack3_lo(input, start + 1) == 0x6e7469 {
            KwAnti
          } else {
            TokIdent
          }
        98 =>
          if pack3_lo(input, start + 1) == 0x6f6f6c {
            KwBool
          } else {
            TokIdent
          }
        99 =>
          match pack3_lo(input, start + 1) {
            0x617365 => KwCase
            0x686172 => KwChar
            _ => TokIdent
          }
        100 =>
          if pack3_lo(input, start + 1) == 0x657363 {
            KwDesc
          } else {
            TokIdent
          }
        101 =>
          if pack3_lo(input, start + 1) == 0x6c7365 {
            KwElse
          } else {
            TokIdent
          }
        102 =>
          match pack3_lo(input, start + 1) {
            0x726f6d => KwFrom
            0x756c6c => KwFull
            _ => TokIdent
          }
        105 =>
          if pack3_lo(input, start + 1) == 0x6e746f {
            KwInto
          } else {
            TokIdent
          }
        106 =>
          if pack3_lo(input, start + 1) == 0x6f696e {
            KwJoin
          } else {
            TokIdent
          }
        108 =>
          match pack3_lo(input, start + 1) {
            0x656674 => KwLeft
            0x696b65 => KwLike
            _ => TokIdent
          }
        110 =>
          if pack3_lo(input, start + 1) == 0x756c6c {
            KwNull
          } else {
            TokIdent
          }
        114 =>
          if pack3_lo(input, start + 1) == 0x65616c {
            KwReal
          } else {
            TokIdent
          }
        115 =>
          if pack3_lo(input, start + 1) == 0x656d69 {
            KwSemi
          } else {
            TokIdent
          }
        116 =>
          match pack3_lo(input, start + 1) {
            0x727565 => KwTrue
            0x68656e => KwThen
            0x657874 => KwText
            _ => TokIdent
          }
        118 =>
          if pack3_lo(input, start + 1) == 0x696577 {
            KwView
          } else {
            TokIdent
          }
        119 =>
          match pack3_lo(input, start + 1) {
            0x68656e => KwWhen
            0x697468 => KwWith
            _ => TokIdent
          }
        _ => TokIdent
      }
    5 =>
      match b0 {
        99 =>
          match pack4_lo(input, start + 1) {
            0x726f7373 => KwCross
            0x6f756e74 => KwCount
            _ => TokIdent
          }
        102 =>
          match pack4_lo(input, start + 1) {
            0x616c7365 => KwFalse
            0x6c6f6174 => KwFloat
            _ => TokIdent
          }
        103 =>
          if pack4_lo(input, start + 1) == 0x726f7570 {
            KwGroup
          } else {
            TokIdent
          }
        105 =>
          if pack4_lo(input, start + 1) == 0x6e6e6572 {
            KwInner
          } else {
            TokIdent
          }
        108 =>
          if pack4_lo(input, start + 1) == 0x696d6974 {
            KwLimit
          } else {
            TokIdent
          }
        111 =>
          match pack4_lo(input, start + 1) {
            0x75746572 => KwOuter
            0x72646572 => KwOrder
            _ => TokIdent
          }
        114 =>
          if pack4_lo(input, start + 1) == 0x69676874 {
            KwRight
          } else {
            TokIdent
          }
        116 =>
          if pack4_lo(input, start + 1) == 0x61626c65 {
            KwTable
          } else {
            TokIdent
          }
        117 =>
          match pack4_lo(input, start + 1) {
            0x73696e67 => KwUsing
            0x6e696f6e => KwUnion
            _ => TokIdent
          }
        119 =>
          if pack4_lo(input, start + 1) == 0x68657265 {
            KwWhere
          } else {
            TokIdent
          }
        _ => TokIdent
      }
    6 =>
      match b0 {
        98 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 105 &&
            pack4_lo(input, start + 2) == 0x67696e74 {
            KwBigint
          } else {
            TokIdent
          }
        99 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 114 &&
            pack4_lo(input, start + 2) == 0x65617465 {
            KwCreate
          } else {
            TokIdent
          }
        100 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 111 &&
            pack4_lo(input, start + 2) == 0x75626c65 {
            KwDouble
          } else {
            TokIdent
          }
        101 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 120 {
            if pack4_lo(input, start + 2) == 0x69737473 {
              KwExists
            } else if pack4_lo(input, start + 2) == 0x63657074 {
              KwExcept
            } else {
              TokIdent
            }
          } else {
            TokIdent
          }
        104 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 97 &&
            pack4_lo(input, start + 2) == 0x76696e67 {
            KwHaving
          } else {
            TokIdent
          }
        105 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 110 &&
            pack4_lo(input, start + 2) == 0x73657274 {
            KwInsert
          } else {
            TokIdent
          }
        111 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 102 &&
            pack4_lo(input, start + 2) == 0x66736574 {
            KwOffset
          } else {
            TokIdent
          }
        115 =>
          match input.code_unit_at(start + 1).to_int() | 32 {
            101 =>
              if pack4_lo(input, start + 2) == 0x6c656374 {
                KwSelect
              } else {
                TokIdent
              }
            116 =>
              if pack4_lo(input, start + 2) == 0x72696e67 {
                KwString
              } else {
                TokIdent
              }
            _ => TokIdent
          }
        118 =>
          if (input.code_unit_at(start + 1).to_int() | 32) == 97 &&
            pack4_lo(input, start + 2) == 0x6c756573 {
            KwValues
          } else {
            TokIdent
          }
        _ => TokIdent
      }
    7 =>
      match b0 {
        97 =>
          if pack2_lo(input, start + 1) == 0x6e61 &&
            pack4_lo(input, start + 3) == 0x6c797a65 {
            KwAnalyze
          } else {
            TokIdent
          }
        98 =>
          match pack2_lo(input, start + 1) {
            0x6574 =>
              if pack4_lo(input, start + 3) == 0x7765656e {
                KwBetween
              } else {
                TokIdent
              }
            0x6f6f =>
              if pack4_lo(input, start + 3) == 0x6c65616e {
                KwBoolean
              } else {
                TokIdent
              }
            _ => TokIdent
          }
        100 =>
          if pack2_lo(input, start + 1) == 0x6563 &&
            pack4_lo(input, start + 3) == 0x696d616c {
            KwDecimal
          } else {
            TokIdent
          }
        101 =>
          if pack2_lo(input, start + 1) == 0x7870 &&
            pack4_lo(input, start + 3) == 0x6c61696e {
            KwExplain
          } else {
            TokIdent
          }
        105 =>
          if pack2_lo(input, start + 1) == 0x6e74 &&
            pack4_lo(input, start + 3) == 0x65676572 {
            KwInteger
          } else {
            TokIdent
          }
        110 =>
          match pack2_lo(input, start + 1) {
            0x6174 =>
              if pack4_lo(input, start + 3) == 0x7572616c {
                KwNatural
              } else {
                TokIdent
              }
            0x756d =>
              if pack4_lo(input, start + 3) == 0x65726963 {
                KwNumeric
              } else {
                TokIdent
              }
            _ => TokIdent
          }
        118 =>
          if pack2_lo(input, start + 1) == 0x6172 &&
            pack4_lo(input, start + 3) == 0x63686172 {
            KwVarchar
          } else {
            TokIdent
          }
        _ => TokIdent
      }
    8 =>
      match b0 {
        99 =>
          if pack3_lo(input, start + 1) == 0x6f616c &&
            pack4_lo(input, start + 4) == 0x65736365 {
            KwCoalesce
          } else {
            TokIdent
          }
        100 =>
          if pack3_lo(input, start + 1) == 0x697374 &&
            pack4_lo(input, start + 4) == 0x696e6374 {
            KwDistinct
          } else {
            TokIdent
          }
        _ => TokIdent
      }
    9 =>
      if b0 == 105 &&
        (input.code_unit_at(start + 1).to_int() | 32) == 110 &&
        pack4_lo(input, start + 2) == 0x74657273 &&
        pack3_lo(input, start + 6) == 0x656374 {
        KwIntersect
      } else {
        TokIdent
      }
    _ => TokIdent
  }
}

///|
/// Zero-allocation static single-character lowercase ASCII identifier lookup.
fn ascii_lower_1char(code : Int32) -> String {
  match code | 32 {
    97 => "a"
    98 => "b"
    99 => "c"
    100 => "d"
    101 => "e"
    102 => "f"
    103 => "g"
    104 => "h"
    105 => "i"
    106 => "j"
    107 => "k"
    108 => "l"
    109 => "m"
    110 => "n"
    111 => "o"
    112 => "p"
    113 => "q"
    114 => "r"
    115 => "s"
    116 => "t"
    117 => "u"
    118 => "v"
    119 => "w"
    120 => "x"
    121 => "y"
    122 => "z"
    _ => "_"
  }
}

///|
/// Exact IEEE-754 powers of 10 (`10^0 .. 10^22`) for Clinger's fast float path.
fn pow10_exact(exp : Int32) -> Double {
  match exp {
    0 => 1.0
    1 => 10.0
    2 => 100.0
    3 => 1000.0
    4 => 10000.0
    5 => 100000.0
    6 => 1000000.0
    7 => 10000000.0
    8 => 100000000.0
    9 => 1000000000.0
    10 => 10000000000.0
    11 => 100000000000.0
    12 => 1000000000000.0
    13 => 10000000000000.0
    14 => 100000000000000.0
    15 => 1000000000000000.0
    16 => 10000000000000000.0
    17 => 100000000000000000.0
    18 => 1000000000000000000.0
    19 => 10000000000000000000.0
    20 => 100000000000000000000.0
    21 => 1000000000000000000000.0
    _ => 10000000000000000000000.0
  }
}

///|
/// Materialize the current `TokIdent` as a canonical lowercase `String`,
/// using static 1-char constants and a 2-slot slice deduplication cache.
fn Parser::ident_string(self : Parser) -> String {
  if (self.tok_flags & 8) != 0 {
    return self.tok_str
  }
  let s = self.tok_start
  let e = self.tok_end
  let len = e - s
  let input = self.input
  if len == 1 {
    let c0 = input.code_unit_at(s).to_int()
    return if c0 == 95 { "_" } else { ascii_lower_1char(c0) }
  }
  if (self.tok_flags & 1) == 0 {
    if len == self.id0_len &&
      input.unsafe_range_equal(start=s, input, other_start=self.id0_start, len~) {
      return self.id0_str
    }
    if len == self.id1_len &&
      input.unsafe_range_equal(start=s, input, other_start=self.id1_start, len~) {
      return self.id1_str
    }
    let str = input.unsafe_substring(start=s, end=e)
    if self.id_ring == 0 {
      self.id0_start = s
      self.id0_len = len
      self.id0_str = str
      self.id_ring = 1
    } else {
      self.id1_start = s
      self.id1_len = len
      self.id1_str = str
      self.id_ring = 0
    }
    str
  } else {
    input.unsafe_view(start=s, end=e).to_lower().to_owned()
  }
}

///|
/// Advance `self` to the next SQL token in `self.input`.
fn Parser::next_token(self : Parser) -> Unit raise @types.SqlOptError {
  let input = self.input
  let n = self.len
  let mut i = self.pos
  while i < n {
    let c = input.code_unit_at(i).to_int()
    // Fast single-branch reject for all non-whitespace (`c > 32`)
    if c <= 32 && (c == 32 || c == 10 || c == 9 || c == 13) {
      i += 1
      while i < n {
        let ws = input.code_unit_at(i).to_int()
        if ws <= 32 && (ws == 32 || ws == 10 || ws == 9 || ws == 13) {
          i += 1
        } else {
          break
        }
      }
      continue
    }
    // Hot path #1 (~68% of SQL tokens): identifier or keyword `[a-zA-Z_]`
    let lo = c | 32
    if (lo >= 97 && lo <= 122) || c == 95 {
      let start = i
      let mut flags = if c >= 65 && c <= 90 {
        1
      } else if c == 95 {
        2
      } else {
        0
      }
      i += 1
      while i < n {
        let ch = input.code_unit_at(i).to_int()
        if ch >= 97 && ch <= 122 {
          i += 1
        } else if ch >= 65 && ch <= 90 {
          flags = flags | 1
          i += 1
        } else if (ch >= 48 && ch <= 57) || ch == 95 {
          flags = flags | 2
          i += 1
        } else {
          break
        }
      }
      let tok_len = i - start
      self.pos = i
      self.tok_start = start
      self.tok_end = i
      self.tok_flags = flags
      self.tok = if (flags & 2) == 0 && tok_len >= 2 && tok_len <= 9 {
        match_keyword(input, start, tok_len)
      } else {
        TokIdent
      }
      return
    }
    // Punctuation, operators, comments, numbers, and quoted literals
    match c {
      46 => { // '.'
        self.tok = TokDot
        self.pos = i + 1
        return
      }
      44 => { // ','
        self.tok = TokComma
        self.pos = i + 1
        return
      }
      40 => { // '('
        self.tok = TokLParen
        self.pos = i + 1
        return
      }
      41 => { // ')'
        self.tok = TokRParen
        self.pos = i + 1
        return
      }
      61 => { // '='
        self.tok = TokEq
        self.pos = i + 1
        return
      }
      42 => { // '*'
        self.tok = TokStar
        self.pos = i + 1
        return
      }
      43 => { // '+'
        self.tok = TokPlus
        self.pos = i + 1
        return
      }
      59 => { // ';'
        self.tok = TokSemi
        self.pos = i + 1
        return
      }
      37 => { // '%'
        self.tok = TokPercent
        self.pos = i + 1
        return
      }
      45 => { // '-' or '--' single-line comment
        if i + 1 < n && input.code_unit_at(i + 1) == '-' {
          i += 2
          while i < n && input.code_unit_at(i) != '\n' {
            i += 1
          }
          continue
        }
        self.tok = TokMinus
        self.pos = i + 1
        return
      }
      47 => { // '/' or '/* ... */' block comment
        if i + 1 < n && input.code_unit_at(i + 1) == '*' {
          i += 2
          let mut closed = false
          while i + 1 < n {
            if input.code_unit_at(i) == '*' && input.code_unit_at(i + 1) == '/' {
              i += 2
              closed = true
              break
            }
            i += 1
          }
          if !closed {
            raise @types.ParseError("Unterminated block comment")
          }
          continue
        }
        self.tok = TokSlash
        self.pos = i + 1
        return
      }
      60 => { // '<', '<=', '<>'
        if i + 1 < n {
          let next = input.code_unit_at(i + 1).to_int()
          if next == 61 {
            self.tok = TokLe
            self.pos = i + 2
            return
          }
          if next == 62 {
            self.tok = TokNe
            self.pos = i + 2
            return
          }
        }
        self.tok = TokLt
        self.pos = i + 1
        return
      }
      62 => { // '>', '>='
        if i + 1 < n && input.code_unit_at(i + 1) == '=' {
          self.tok = TokGe
          self.pos = i + 2
          return
        }
        self.tok = TokGt
        self.pos = i + 1
        return
      }
      33 => { // '!='
        if i + 1 < n && input.code_unit_at(i + 1) == '=' {
          self.tok = TokNe
          self.pos = i + 2
          return
        }
        raise @types.ParseError("Unexpected character: '!'")
      }
      39 => { // String literal `'...'` with `''` escaping
        let content_start = i + 1
        i = content_start
        while i < n && input.code_unit_at(i) != '\'' {
          i += 1
        }
        if i >= n {
          raise @types.ParseError("Unterminated string literal")
        }
        if i + 1 >= n || input.code_unit_at(i + 1) != '\'' {
          self.tok = TokStr
          self.tok_str = input.unsafe_substring(start=content_start, end=i)
          self.pos = i + 1
          return
        }
        let sb = StringBuilder(capacity=(n - content_start) * 2)
        if i > content_start {
          sb.write_view(input.unsafe_view(start=content_start, end=i))
        }
        sb.write_char('\'')
        i += 2
        let mut seg_start = i
        let mut closed = false
        while i < n {
          if input.code_unit_at(i) == '\'' {
            if i > seg_start {
              sb.write_view(input.unsafe_view(start=seg_start, end=i))
            }
            if i + 1 < n && input.code_unit_at(i + 1) == '\'' {
              sb.write_char('\'')
              i += 2
              seg_start = i
            } else {
              i += 1
              closed = true
              break
            }
          } else {
            i += 1
          }
        }
        if !closed {
          raise @types.ParseError("Unterminated string literal")
        }
        self.tok = TokStr
        self.tok_str = sb.to_string()
        self.pos = i
        return
      }
      34 => { // Quoted identifier `"..."` with `""` escaping
        let content_start = i + 1
        i = content_start
        let mut has_upper = false
        while i < n {
          let cu = input.code_unit_at(i)
          if cu == '"' {
            break
          }
          if cu >= 'A' && cu <= 'Z' {
            has_upper = true
          }
          i += 1
        }
        if i >= n {
          raise @types.ParseError("Unterminated quoted identifier")
        }
        if i + 1 >= n || input.code_unit_at(i + 1) != '"' {
          self.tok = TokIdent
          self.tok_flags = 8
          self.tok_str = if has_upper {
            input.unsafe_view(start=content_start, end=i).to_lower().to_owned()
          } else {
            input.unsafe_substring(start=content_start, end=i)
          }
          self.pos = i + 1
          return
        }
        let sb = StringBuilder(capacity=(n - content_start) * 2)
        if i > content_start {
          sb.write_view(input.unsafe_view(start=content_start, end=i))
        }
        sb.write_char('"')
        i += 2
        let mut seg_start = i
        let mut closed = false
        while i < n {
          if input.code_unit_at(i) == '"' {
            if i > seg_start {
              sb.write_view(input.unsafe_view(start=seg_start, end=i))
            }
            if i + 1 < n && input.code_unit_at(i + 1) == '"' {
              sb.write_char('"')
              i += 2
              seg_start = i
            } else {
              i += 1
              closed = true
              break
            }
          } else {
            i += 1
          }
        }
        if !closed {
          raise @types.ParseError("Unterminated quoted identifier")
        }
        self.tok = TokIdent
        self.tok_flags = 8
        self.tok_str = sb.to_string().to_lower()
        self.pos = i
        return
      }
      48..<=57 => {
        // Single-pass numeric literal (`Int32` fast path for <=9 sig digits + Clinger IEEE-754 float)
        let start = i
        let mut acc32 : Int32 = 0
        let mut mantissa : UInt64 = 0UL
        let mut sig_digits : Int32 = 0
        let mut many_digits = false
        while i < n {
          let d = input.code_unit_at(i).to_int() - 48
          if d >= 0 && d <= 9 {
            if d != 0 || sig_digits > 0 {
              if sig_digits < 9 {
                acc32 = acc32 * 10 + d
                sig_digits += 1
              } else if sig_digits == 9 {
                mantissa = acc32.reinterpret_as_uint().to_uint64() * 10UL +
                  d.reinterpret_as_uint().to_uint64()
                sig_digits = 10
              } else if sig_digits < 19 {
                mantissa = mantissa * 10UL + d.reinterpret_as_uint().to_uint64()
                sig_digits += 1
              } else {
                many_digits = true
              }
            }
            i += 1
          } else {
            break
          }
        }
        let mut is_float = false
        let mut frac_digits : Int32 = 0
        if i + 1 < n && input.code_unit_at(i) == '.' {
          let d0 = input.code_unit_at(i + 1).to_int() - 48
          if d0 >= 0 && d0 <= 9 {
            is_float = true
            i += 1
            while i < n {
              let d = input.code_unit_at(i).to_int() - 48
              if d >= 0 && d <= 9 {
                if frac_digits < 10000 {
                  frac_digits += 1
                } else {
                  many_digits = true
                }
                if d != 0 || sig_digits > 0 {
                  if sig_digits < 9 {
                    acc32 = acc32 * 10 + d
                    sig_digits += 1
                  } else if sig_digits == 9 {
                    mantissa = acc32.reinterpret_as_uint().to_uint64() * 10UL +
                      d.reinterpret_as_uint().to_uint64()
                    sig_digits = 10
                  } else if sig_digits < 19 {
                    mantissa = mantissa * 10UL +
                      d.reinterpret_as_uint().to_uint64()
                    sig_digits += 1
                  } else {
                    many_digits = true
                  }
                }
                i += 1
              } else {
                break
              }
            }
          }
        }
        let mut exp_neg = false
        let mut exp_val : Int32 = 0
        if i < n {
          let ec = input.code_unit_at(i).to_int()
          if ec == 101 || ec == 69 {
            let mut exp_i = i + 1
            if exp_i < n {
              let sc = input.code_unit_at(exp_i).to_int()
              if sc == 43 {
                exp_i += 1
              } else if sc == 45 {
                exp_neg = true
                exp_i += 1
              }
            }
            if exp_i < n {
              let ed0 = input.code_unit_at(exp_i).to_int() - 48
              if ed0 >= 0 && ed0 <= 9 {
                is_float = true
                i = exp_i
                while i < n {
                  let ed = input.code_unit_at(i).to_int() - 48
                  if ed >= 0 && ed <= 9 {
                    if exp_val < 10000 {
                      exp_val = exp_val * 10 + ed
                    } else {
                      many_digits = true
                    }
                    i += 1
                  } else {
                    break
                  }
                }
              } else {
                raise @types.ParseError("Invalid exponent in numeric literal")
              }
            } else {
              raise @types.ParseError("Invalid exponent in numeric literal")
            }
          }
        }
        self.pos = i
        if !is_float {
          if sig_digits <= 9 {
            self.tok = TokInt
            self.tok_int = acc32
            return
          }
          if many_digits || mantissa > 2147483648UL {
            raise @types.ParseError("Integer literal overflow")
          }
          if mantissa == 2147483648UL {
            self.tok = TokIntMinAbs
          } else {
            self.tok = TokInt
            self.tok_int = mantissa.to_int()
          }
          return
        }
        let exp = (if exp_neg { -exp_val } else { exp_val }) - frac_digits
        if !many_digits && exp >= -22 && exp <= 22 {
          if sig_digits <= 9 {
            let v = acc32.to_double()
            self.tok = TokFloat
            self.tok_float = if exp == 0 {
              v
            } else if exp > 0 {
              v * pow10_exact(exp)
            } else {
              v / pow10_exact(-exp)
            }
            return
          }
          if mantissa <= 9007199254740992UL {
            let v = mantissa.to_double()
            self.tok = TokFloat
            self.tok_float = if exp == 0 {
              v
            } else if exp > 0 {
              v * pow10_exact(exp)
            } else {
              v / pow10_exact(-exp)
            }
            return
          }
        }
        let view = input.unsafe_view(start~, end=i)
        let dv = @string.parse_double(view) catch {
          _ =>
            raise @types.ParseError("Invalid float literal: " + view.to_owned())
        }
        self.tok = TokFloat
        self.tok_float = dv
        return
      }
      _ => {
        let bad = match input.get_char(i) {
          Some(ch) => ch.to_string()
          None => "?"
        }
        raise @types.ParseError("Unexpected character: '" + bad + "'")
      }
    }
  }
  self.pos = n
  self.tok = TokEof
}

///|
fn Parser::to_public_token(self : Parser) -> Token {
  match self.tok {
    TokEof => Eof
    TokIdent => Ident(self.ident_string())
    TokStr => StrLit(self.tok_str)
    TokInt => IntLit(self.tok_int)
    TokIntMinAbs => IntMinAbs
    TokFloat => FloatLit(self.tok_float)
    TokStar => Star
    TokPlus => Plus
    TokMinus => Minus
    TokSlash => Slash
    TokPercent => Percent
    TokEq => Eq
    TokNe => Ne
    TokLt => Lt
    TokLe => Le
    TokGt => Gt
    TokGe => Ge
    TokLParen => LParen
    TokRParen => RParen
    TokComma => Comma
    TokDot => Dot
    TokSemi => Semi
    KwSelect => Kw("SELECT")
    KwWith => Kw("WITH")
    KwUnion => Kw("UNION")
    KwAll => Kw("ALL")
    KwIntersect => Kw("INTERSECT")
    KwExcept => Kw("EXCEPT")
    KwFrom => Kw("FROM")
    KwWhere => Kw("WHERE")
    KwAnd => Kw("AND")
    KwOr => Kw("OR")
    KwNot => Kw("NOT")
    KwAs => Kw("AS")
    KwJoin => Kw("JOIN")
    KwNatural => Kw("NATURAL")
    KwInner => Kw("INNER")
    KwLeft => Kw("LEFT")
    KwRight => Kw("RIGHT")
    KwFull => Kw("FULL")
    KwOuter => Kw("OUTER")
    KwCross => Kw("CROSS")
    KwSemi => Kw("SEMI")
    KwAnti => Kw("ANTI")
    KwOn => Kw("ON")
    KwUsing => Kw("USING")
    KwGroup => Kw("GROUP")
    KwBy => Kw("BY")
    KwHaving => Kw("HAVING")
    KwOrder => Kw("ORDER")
    KwAsc => Kw("ASC")
    KwDesc => Kw("DESC")
    KwLimit => Kw("LIMIT")
    KwOffset => Kw("OFFSET")
    KwDistinct => Kw("DISTINCT")
    KwIn => Kw("IN")
    KwExists => Kw("EXISTS")
    KwBetween => Kw("BETWEEN")
    KwIs => Kw("IS")
    KwNull => Kw("NULL")
    KwTrue => Kw("TRUE")
    KwFalse => Kw("FALSE")
    KwLike => Kw("LIKE")
    KwCase => Kw("CASE")
    KwWhen => Kw("WHEN")
    KwThen => Kw("THEN")
    KwElse => Kw("ELSE")
    KwEnd => Kw("END")
    KwCoalesce => Kw("COALESCE")
    KwCount => Kw("COUNT")
    KwSum => Kw("SUM")
    KwAvg => Kw("AVG")
    KwMin => Kw("MIN")
    KwMax => Kw("MAX")
    KwCreate => Kw("CREATE")
    KwTable => Kw("TABLE")
    KwView => Kw("VIEW")
    KwInsert => Kw("INSERT")
    KwInto => Kw("INTO")
    KwValues => Kw("VALUES")
    KwInt => Kw("INT")
    KwInteger => Kw("INTEGER")
    KwBigint => Kw("BIGINT")
    KwFloat => Kw("FLOAT")
    KwDouble => Kw("DOUBLE")
    KwReal => Kw("REAL")
    KwDecimal => Kw("DECIMAL")
    KwNumeric => Kw("NUMERIC")
    KwText => Kw("TEXT")
    KwVarchar => Kw("VARCHAR")
    KwChar => Kw("CHAR")
    KwString => Kw("STRING")
    KwBool => Kw("BOOL")
    KwBoolean => Kw("BOOLEAN")
    KwExplain => Kw("EXPLAIN")
    KwAnalyze => Kw("ANALYZE")
  }
}

///|
/// Tokenize a SQL input string into `Array[Token]` ending with `Eof`.
pub fn tokenize(input : String) -> Array[Token] raise @types.SqlOptError {
  let cap = input.length() / 4 + 4
  let tokens : Array[Token] = Array(capacity=cap)
  let p = Parser::new(input)
  while !(p.tok is TokEof) {
    tokens.push(p.to_public_token())
    p.next_token()
  }
  tokens.push(Eof)
  tokens
}
