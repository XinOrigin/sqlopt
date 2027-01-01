///|
/// Keep frame keywords contextual so columns named rows, range, etc. still work.
fn Parser::eat_frame_word(
  self : Parser,
  word : String,
) -> Bool raise @types.SqlOptError {
  if self.tok is TokIdent && self.ident_string() == word {
    self.next_token()
    true
  } else {
    false
  }
}

///|
fn Parser::parse_rows_offset(self : Parser) -> Int32 raise @types.SqlOptError {
  guard self.tok is TokInt else {
    raise @types.ParseError(
      "ROWS offset must be a non-negative integer literal",
    )
  }
  let offset = self.tok_int
  self.next_token()
  offset
}

///|
fn[T] Parser::parse_frame_bound(
  self : Parser,
  offset : (Parser) -> T raise @types.SqlOptError,
) -> WindowBound[T] raise @types.SqlOptError {
  if self.eat_frame_word("current") {
    guard self.eat_frame_word("row") else {
      raise @types.ParseError("Expected ROW after CURRENT")
    }
    return CurrentRow
  }
  let n = if self.eat_frame_word("unbounded") {
    None
  } else {
    if self.tok is TokPlus {
      self.next_token()
    }
    Some(offset(self))
  }
  if self.eat_frame_word("preceding") {
    match n {
      None => UnboundedPreceding
      Some(v) => Preceding(v)
    }
  } else if self.eat_frame_word("following") {
    match n {
      None => UnboundedFollowing
      Some(v) => Following(v)
    }
  } else {
    raise @types.ParseError("Expected PRECEDING or FOLLOWING in window frame")
  }
}

///|
fn[T] Parser::parse_frame_bounds(
  self : Parser,
  offset : (Parser) -> T raise @types.SqlOptError,
) -> (WindowBound[T], WindowBound[T]) raise @types.SqlOptError {
  let between = self.tok is KwBetween
  if between {
    self.next_token()
  }
  let lo = self.parse_frame_bound(offset)
  let hi = if between {
    guard self.tok is KwAnd else {
      raise @types.ParseError("Expected AND in window frame")
    }
    self.next_token()
    self.parse_frame_bound(offset)
  } else {
    CurrentRow
  }
  // SQLite checks bound categories. Reversed offsets of the same category
  // are legal and can describe an empty frame.
  match (lo, hi) {
    (UnboundedFollowing, _) =>
      raise @types.ParseError(
        "Window frame cannot start with UNBOUNDED FOLLOWING",
      )
    (_, UnboundedPreceding) =>
      raise @types.ParseError(
        "Window frame cannot end with UNBOUNDED PRECEDING",
      )
    (CurrentRow, Preceding(_)) | (Following(_), CurrentRow | Preceding(_)) =>
      raise @types.ParseError("Invalid window frame boundary order")
    _ => (lo, hi)
  }
}

///|
fn Parser::parse_range_offset(self : Parser) -> Double raise @types.SqlOptError {
  let n = match self.tok {
    TokInt => self.tok_int.to_double()
    TokFloat if !self.tok_float.is_inf() && !self.tok_float.is_nan() =>
      self.tok_float
    _ =>
      raise @types.ParseError(
        "RANGE offset must be a finite non-negative numeric literal",
      )
  }
  self.next_token()
  n
}
