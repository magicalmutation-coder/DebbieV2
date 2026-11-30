# modules\chess\chess.psm1
#
# Chess for two seats. The pack is the referee: it generates every legal move
# itself, so a model cannot invent one - it can only choose from the list. That
# is what makes it a game an LLM can play badly but never cheat at.
#
#   New-GameState -Seats            the standard starting position
#   Get-LegalMoves -State -Seat     every legal move for that seat (check filtered)
#   Apply-Move -State -Seat -Move   apply a legal move ('e2e4', promotion is auto-queen)
#   Get-SeatView -State -Seat       an ASCII board, the side to move, check and last move
#   Get-Board -State -Seat          8x8 grid of pieces; legal targets are clickable
#   Get-Winner -State               mate, stalemate, 50-move draw, or $null
#   Get-Metrics -State              material and piece count per seat, for the charts
#
# Rules covered: castling (both sides, with every legality condition), en passant,
# promotion to a queen, check, checkmate, stalemate and the fifty-move rule. Threefold
# repetition and insufficient material are not tracked - the pack says so in its
# description rather than pretending otherwise.

function ConvertTo-ChessBoard {
    # 64 squares, a8 first, h1 last. White is upper case, black lower.
    param($Array)
    $out = @()
    for ($i = 0; $i -lt 64; $i++) {
        $v = ''
        if ($Array -and $i -lt @($Array).Count) { $v = [string]@($Array)[$i] }
        $out += $v
    }
    return [object[]]$out
}

function ConvertTo-ChessSquare {
    param([int]$Index)
    $file = [string][char](97 + ($Index % 8))
    $rank = [string](8 - [math]::Floor($Index / 8))
    return ($file + $rank)
}

function ConvertFrom-ChessSquare {
    param([string]$Name)
    $m = [regex]::Match(([string]$Name).Trim().ToLowerInvariant(), '^([a-h])([1-8])$')
    if (-not $m.Success) { return -1 }
    $file = [int][char]$m.Groups[1].Value - 97
    $rank = [int]$m.Groups[2].Value
    return ((8 - $rank) * 8 + $file)
}

function Test-ChessWhite {
    param([string]$Piece)
    return ($Piece -ceq $Piece.ToUpperInvariant().ToString())
}

function Test-ChessAttacked {
    # Is square $Sq attacked by the side $ByWhite? Used for check, castling through
    # check, and nothing else - it deliberately does not know whose move it is.
    param($Board, [int]$Sq, [bool]$ByWhite)

    $r = [int][math]::Floor($Sq / 8)
    $f = $Sq % 8
    $pawn = $(if ($ByWhite) { 'P' } else { 'p' })
    $knight = $(if ($ByWhite) { 'N' } else { 'n' })
    $king = $(if ($ByWhite) { 'K' } else { 'k' })
    $rook = $(if ($ByWhite) { 'R' } else { 'r' })
    $bishop = $(if ($ByWhite) { 'B' } else { 'b' })
    $queen = $(if ($ByWhite) { 'Q' } else { 'q' })

    # A white pawn on the row below (higher row number) attacks upwards.
    $pr = $(if ($ByWhite) { $r + 1 } else { $r - 1 })
    if ($pr -ge 0 -and $pr -le 7) {
        foreach ($df in @(-1, 1)) {
            $ff = $f + $df
            if ($ff -lt 0 -or $ff -gt 7) { continue }
            if ([string]$Board[$pr * 8 + $ff] -ceq $pawn) { return $true }
        }
    }

    foreach ($d in @(@(-2, -1), @(-2, 1), @(-1, -2), @(-1, 2), @(1, -2), @(1, 2), @(2, -1), @(2, 1))) {
        $rr = $r + $d[0]
        $ff = $f + $d[1]
        if ($rr -lt 0 -or $rr -gt 7 -or $ff -lt 0 -or $ff -gt 7) { continue }
        if ([string]$Board[$rr * 8 + $ff] -ceq $knight) { return $true }
    }

    foreach ($d in @(@(-1, -1), @(-1, 1), @(1, -1), @(1, 1), @(-1, 0), @(1, 0), @(0, -1), @(0, 1))) {
        $rr = $r + $d[0]
        $ff = $f + $d[1]
        if ($rr -lt 0 -or $rr -gt 7 -or $ff -lt 0 -or $ff -gt 7) { continue }
        if ([string]$Board[$rr * 8 + $ff] -ceq $king) { return $true }
    }

    # Sliding pieces: outwards until something blocks.
    foreach ($d in @(@(-1, 0), @(1, 0), @(0, -1), @(0, 1), @(-1, -1), @(-1, 1), @(1, -1), @(1, 1))) {
        $diagonal = ($d[0] -ne 0 -and $d[1] -ne 0)
        $rr = $r + $d[0]
        $ff = $f + $d[1]
        while ($rr -ge 0 -and $rr -le 7 -and $ff -ge 0 -and $ff -le 7) {
            $piece = [string]$Board[$rr * 8 + $ff]
            if ($piece) {
                if ($piece -ceq $queen) { return $true }
                if ($diagonal -and $piece -ceq $bishop) { return $true }
                if (-not $diagonal -and $piece -ceq $rook) { return $true }
                break
            }
            $rr += $d[0]
            $ff += $d[1]
        }
    }
    return $false
}

function Find-ChessKing {
    param($Board, [bool]$White)
    $k = $(if ($White) { 'K' } else { 'k' })
    for ($i = 0; $i -lt 64; $i++) { if ([string]$Board[$i] -ceq $k) { return $i } }
    return -1
}

function Get-ChessPseudoMoves {
    # Every move that ignores whether it leaves the mover's king in check.
    param($State, [bool]$White, [int]$Seat)

    $board = ConvertTo-ChessBoard $State.board
    $moves = @()
    $own = $(if ($White) { @('P', 'N', 'B', 'R', 'Q', 'K') } else { @('p', 'n', 'b', 'r', 'q', 'k') })
    $enemy = $(if ($White) { @('p', 'n', 'b', 'r', 'q', 'k') } else { @('P', 'N', 'B', 'R', 'Q', 'K') })

    for ($sq = 0; $sq -lt 64; $sq++) {
        $piece = [string]$board[$sq]
        if (-not $piece -or $own -cnotcontains $piece) { continue }
        $r = [int][math]::Floor($sq / 8)
        $f = $sq % 8
        $lower = $piece.ToLowerInvariant()

        if ($lower -eq 'p') {
            $dir = $(if ($White) { -1 } else { 1 })
            $startRank = $(if ($White) { 6 } else { 1 })
            $promoRank = $(if ($White) { 0 } else { 7 })
            $one = ($r + $dir) * 8 + $f
            if ($r + $dir -ge 0 -and $r + $dir -le 7 -and -not [string]$board[$one]) {
                $moves += [pscustomobject]@{ from = $sq; to = $one; promo = ($r + $dir -eq $promoRank) }
                if ($r -eq $startRank) {
                    $two = ($r + 2 * $dir) * 8 + $f
                    if (-not [string]$board[$two]) {
                        $moves += [pscustomobject]@{ from = $sq; to = $two; promo = $false; double = $true }
                    }
                }
            }
            foreach ($df in @(-1, 1)) {
                $ff = $f + $df
                $rr = $r + $dir
                if ($ff -lt 0 -or $ff -gt 7 -or $rr -lt 0 -or $rr -gt 7) { continue }
                $target = $rr * 8 + $ff
                $tp = [string]$board[$target]
                if ($tp -and $enemy -ccontains $tp) {
                    $moves += [pscustomobject]@{ from = $sq; to = $target; promo = ($rr -eq $promoRank) }
                } elseif ($tp -eq '' -and [string]$State.ep) {
                    $epSq = ConvertFrom-ChessSquare $State.ep
                    if ($epSq -eq $target) {
                        $moves += [pscustomobject]@{ from = $sq; to = $target; promo = $false; enpassant = $true }
                    }
                }
            }
            continue
        }

        if ($lower -eq 'n') {
            foreach ($d in @(@(-2, -1), @(-2, 1), @(-1, -2), @(-1, 2), @(1, -2), @(1, 2), @(2, -1), @(2, 1))) {
                $rr = $r + $d[0]
                $ff = $f + $d[1]
                if ($rr -lt 0 -or $rr -gt 7 -or $ff -lt 0 -or $ff -gt 7) { continue }
                $tp = [string]$board[$rr * 8 + $ff]
                if ($tp -and $own -ccontains $tp) { continue }
                $moves += [pscustomobject]@{ from = $sq; to = ($rr * 8 + $ff); promo = $false }
            }
            continue
        }

        if ($lower -eq 'k') {
            foreach ($d in @(@(-1, -1), @(-1, 0), @(-1, 1), @(0, -1), @(0, 1), @(1, -1), @(1, 0), @(1, 1))) {
                $rr = $r + $d[0]
                $ff = $f + $d[1]
                if ($rr -lt 0 -or $rr -gt 7 -or $ff -lt 0 -or $ff -gt 7) { continue }
                $tp = [string]$board[$rr * 8 + $ff]
                if ($tp -and $own -ccontains $tp) { continue }
                $moves += [pscustomobject]@{ from = $sq; to = ($rr * 8 + $ff); promo = $false }
            }
            # Castling. Every condition is checked here: the right, empty squares,
            # the king not in check, and the square it crosses not attacked.
            $rights = [string]$State.castling
            $homeRank = $(if ($White) { 7 } else { 0 })
            if ($r -eq $homeRank -and $f -eq 4) {
                $kRight = $(if ($White) { 'K' } else { 'k' })
                $qRight = $(if ($White) { 'Q' } else { 'q' })
                if ($rights.Contains($kRight) -and -not [string]$board[$homeRank * 8 + 5] -and -not [string]$board[$homeRank * 8 + 6]) {
                    if (-not (Test-ChessAttacked -Board $board -Sq $sq -ByWhite (-not $White)) -and
                        -not (Test-ChessAttacked -Board $board -Sq ($homeRank * 8 + 5) -ByWhite (-not $White))) {
                        $moves += [pscustomobject]@{ from = $sq; to = ($homeRank * 8 + 6); promo = $false; castle = 'K' }
                    }
                }
                if ($rights.Contains($qRight) -and -not [string]$board[$homeRank * 8 + 3] -and
                    -not [string]$board[$homeRank * 8 + 2] -and -not [string]$board[$homeRank * 8 + 1]) {
                    if (-not (Test-ChessAttacked -Board $board -Sq $sq -ByWhite (-not $White)) -and
                        -not (Test-ChessAttacked -Board $board -Sq ($homeRank * 8 + 3) -ByWhite (-not $White))) {
                        $moves += [pscustomobject]@{ from = $sq; to = ($homeRank * 8 + 2); promo = $false; castle = 'Q' }
                    }
                }
            }
            continue
        }

        $sliding = ($lower -in @('b', 'r', 'q'))
        $directions = @()
        if ($lower -in @('r', 'q')) { $directions += @(@(-1, 0), @(1, 0), @(0, -1), @(0, 1)) }
        if ($lower -in @('b', 'q')) { $directions += @(@(-1, -1), @(-1, 1), @(1, -1), @(1, 1)) }
        foreach ($d in $directions) {
            $rr = $r + $d[0]
            $ff = $f + $d[1]
            while ($rr -ge 0 -and $rr -le 7 -and $ff -ge 0 -and $ff -le 7) {
                $tp = [string]$board[$rr * 8 + $ff]
                if ($tp -and $own -ccontains $tp) { break }
                $moves += [pscustomobject]@{ from = $sq; to = ($rr * 8 + $ff); promo = $false }
                if ($tp) { break }
                $rr += $d[0]
                $ff += $d[1]
            }
        }
    }
    return @($moves)
}

function Copy-ChessState {
    param($State)
    $board = ConvertTo-ChessBoard $State.board
    $cells = @()
    foreach ($p in $board) { $cells += [string]$p }
    return [pscustomobject]@{
        board    = [object[]]$cells
        turn     = [int]$State.turn
        castling = [string]$State.castling
        ep       = [string]$State.ep
        halfmove = [int]$State.halfmove
        players  = [int]$State.players
        winner   = [int]$State.winner
        drawn    = [bool]$State.drawn
        last     = $State.last
    }
}

function Invoke-ChessMove {
    # Apply one move object to a board array and return the new board plus the
    # bookkeeping. No legality test here: callers pass pseudo-legal moves and the
    # king-safety filter in Get-LegalMoves is what makes them legal.
    param($State, $Move, [bool]$White)

    $board = ConvertTo-ChessBoard $State.board
    $from = [int]$Move.from
    $to = [int]$Move.to
    $piece = [string]$board[$from]
    $lower = $piece.ToLowerInvariant()

    $castling = [string]$State.castling
    $ep = ''
    $halfmove = [int]$State.halfmove + 1
    $captured = [string]$board[$to]

    if ($lower -eq 'p' -or $captured) { $halfmove = 0 }

    # En passant capture: the pawn is beside the target, not on it.
    if ($Move.enpassant) {
        $fromRank = [int][math]::Floor($from / 8)
        $toFile = $to % 8
        $board[$fromRank * 8 + $toFile] = ''
    }
    if ($Move.double) {
        $epRank = $(if ($White) { [int][math]::Floor($to / 8) + 1 } else { [int][math]::Floor($to / 8) - 1 })
        $ep = ConvertTo-ChessSquare ($epRank * 8 + ($to % 8))
    }

    if ($Move.castle) {
        $homeRank = $(if ($White) { 7 } else { 0 })
        if ([string]$Move.castle -eq 'K') {
            $board[$homeRank * 8 + 5] = [string]$board[$homeRank * 8 + 7]
            $board[$homeRank * 8 + 7] = ''
        } else {
            $board[$homeRank * 8 + 3] = [string]$board[$homeRank * 8 + 0]
            $board[$homeRank * 8 + 0] = ''
        }
    }

    $board[$from] = ''
    if ($Move.promo) {
        $board[$to] = $(if ($White) { 'Q' } else { 'q' })
    } else {
        $board[$to] = $piece
    }

    # Castle rights fall when a king or a corner rook moves, or when a rook is taken.
    if ($lower -eq 'k') {
        if ($White) { $castling = $castling.Replace('K', '').Replace('Q', '') }
        else { $castling = $castling.Replace('k', '').Replace('q', '') }
    }
    if ($lower -eq 'r') {
        if ($from -eq 63) { $castling = $castling.Replace('K', '') }
        if ($from -eq 56) { $castling = $castling.Replace('Q', '') }
        if ($from -eq 7) { $castling = $castling.Replace('k', '') }
        if ($from -eq 0) { $castling = $castling.Replace('q', '') }
    }
    if ($to -eq 63) { $castling = $castling.Replace('K', '') }
    if ($to -eq 56) { $castling = $castling.Replace('Q', '') }
    if ($to -eq 7) { $castling = $castling.Replace('k', '') }
    if ($to -eq 0) { $castling = $castling.Replace('q', '') }

    return [pscustomobject]@{ board = [object[]]$board; castling = $castling; ep = $ep; halfmove = $halfmove; captured = $captured }
}

function Get-ChessLegal {
    # Pseudo-legal, then keep only moves that leave the mover's king safe.
    param($State, [bool]$White)

    $out = @()
    foreach ($m in (Get-ChessPseudoMoves -State $State -White $White)) {
        $applied = Invoke-ChessMove -State $State -Move $m -White $White
        $king = Find-ChessKing -Board $applied.board -White $White
        if ($king -lt 0) { continue }
        if (Test-ChessAttacked -Board $applied.board -Sq $king -ByWhite (-not $White)) { continue }
        $out += [pscustomobject]@{
            from = [int]$m.from; to = [int]$m.to; promo = [bool]$m.promo
            castle = [string]$m.castle; enpassant = [bool]$m.enpassant; double = [bool]$m.double
            captured = [string]$applied.captured
        }
    }
    return @($out)
}

function Get-ChessMoveId {
    param($Move)
    $id = ((ConvertTo-ChessSquare ([int]$Move.from)) + (ConvertTo-ChessSquare ([int]$Move.to)))
    if ($Move.promo) { $id += 'q' }
    return $id
}

function New-GameState {
    param($Seats)

    $n = @($Seats).Count
    if ($n -ne 2) { throw 'chess is a two-seat game' }
    $back = @('r', 'n', 'b', 'q', 'k', 'b', 'n', 'r')
    $board = @()
    foreach ($p in $back) { $board += $p }
    for ($i = 0; $i -lt 8; $i++) { $board += 'p' }
    for ($i = 0; $i -lt 32; $i++) { $board += '' }
    for ($i = 0; $i -lt 8; $i++) { $board += 'P' }
    foreach ($p in $back) { $board += $p.ToUpperInvariant() }

    return [pscustomobject]@{
        board    = [object[]]$board
        turn     = 0
        castling = 'KQkq'
        ep       = ''
        halfmove = 0
        players  = 2
        winner   = -1
        drawn    = $false
        last     = $null
    }
}

function Get-LegalMoves {
    param($State, [int]$Seat)

    $white = ($Seat -eq 0)
    $out = @()
    foreach ($m in (Get-ChessLegal -State $State -White $white)) {
        $id = Get-ChessMoveId $m
        $fromName = ConvertTo-ChessSquare ([int]$m.from)
        $toName = ConvertTo-ChessSquare ([int]$m.to)
        $label = ($fromName + '-' + $toName)
        if ($m.castle) { $label += ' (castle)' }
        if ($m.promo) { $label += ' (promotes to queen)' }
        if ($m.captured) { $label += ' takes ' + $m.captured }
        $out += [pscustomobject]@{ id = $id; label = $label }
    }
    return @($out)
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)

    if ($Seat -ne [int]$State.turn) { throw ('it is seat ' + ([int]$State.turn + 1) + '''s move, not seat ' + ($Seat + 1) + '''s') }
    $raw = ([string]$Move).Trim().ToLowerInvariant() -replace '\s+', ' '
    $m = [regex]::Match($raw, '^([a-h][1-8])([a-h][1-8])([qrbn])?$')
    if (-not $m.Success) { throw ('a move is from-square then to-square, like "e2e4", not "' + $Move + '"') }
    $from = ConvertFrom-ChessSquare $m.Groups[1].Value
    $to = ConvertFrom-ChessSquare $m.Groups[2].Value
    $white = ($Seat -eq 0)

    $legal = @(Get-ChessLegal -State $State -White $white)
    $pick = @($legal | Where-Object { [int]$_.from -eq $from -and [int]$_.to -eq $to })[0]
    if (-not $pick) {
        # A move that is in the rules but leaves the king in check gets its own
        # sentence, because that is what a beginner (or a model) does most.
        $pseudo = @(Get-ChessPseudoMoves -State $State -White $white | Where-Object { [int]$_.from -eq $from -and [int]$_.to -eq $to })
        if ($pseudo.Count) { throw ('that move would leave your king in check - choose another') }
        $piece = [string](ConvertTo-ChessBoard $State.board)[$from]
        if (-not $piece) { throw ('there is no piece on ' + $m.Groups[1].Value) }
        throw ('"' + $raw + '" is not a legal move - pick one from the legal list')
    }

    $applied = Invoke-ChessMove -State $State -Move $pick -White $white
    $next = Copy-ChessState $State
    $next.board = [object[]]$applied.board
    $next.turn = 1 - [int]$State.turn
    $next.castling = [string]$applied.castling
    $next.ep = [string]$applied.ep
    $next.halfmove = [int]$applied.halfmove

    $pieceName = [string]$State.board[$from]
    $note = ($m.Groups[1].Value + '-' + $m.Groups[2].Value)
    if ($applied.captured) { $note += ' takes ' + $applied.captured }
    if ($pick.castle) { $note += ' (castles)' }
    if ($pick.promo) { $note += ' promotes to a queen' }

    # Mate and check are facts, so they belong in the note rather than in the
    # model's imagination.
    $oppWhite = (-not $white)
    $oppKing = Find-ChessKing -Board $applied.board -White $oppWhite
    $check = ($oppKing -ge 0 -and (Test-ChessAttacked -Board $applied.board -Sq $oppKing -ByWhite $white))
    $oppMoves = @()
    if ($check) {
        $probe = Copy-ChessState $next
        $oppMoves = @(Get-ChessLegal -State $probe -White $oppWhite)
        if (-not $oppMoves.Count) { $note += ' - checkmate' }
        else { $note += ' - check' }
    } elseif ([int]$next.halfmove -ge 100) {
        $next.drawn = $true
        $note += ' - fifty moves without a pawn move or capture, so it is a draw'
    } else {
        $probe = Copy-ChessState $next
        $oppMoves = @(Get-ChessLegal -State $probe -White $oppWhite)
        if ($oppMoves.Count -eq 0) {
            $next.drawn = $true
            $note += ' - stalemate, so it is a draw'
        }
    }

    $next.last = [pscustomobject]@{ seat = $Seat; move = $note; from = [string]$m.Groups[1].Value; to = [string]$m.Groups[2].Value }
    return @{ state = $next; note = $note; turnDone = $true }
}

function Get-ChessAscii {
    param($Board)
    $rows = @()
    for ($r = 0; $r -lt 8; $r++) {
        $line = @()
        for ($f = 0; $f -lt 8; $f++) {
            $p = [string]$Board[$r * 8 + $f]
            $line += $(if ($p) { $p } else { '.' })
        }
        $rows += (([string](8 - $r)) + '  ' + ($line -join ' '))
    }
    $rows += '   a b c d e f g h'
    return ($rows -join "`n")
}

function Get-SeatView {
    param($State, [int]$Seat)

    $board = ConvertTo-ChessBoard $State.board
    $white = ($Seat -eq 0)
    $myKing = Find-ChessKing -Board $board -White $white
    $inCheck = ($myKing -ge 0 -and (Test-ChessAttacked -Board $board -Sq $myKing -ByWhite (-not $white)))
    $mine = @(Get-ChessLegal -State $State -White $white)

    $lines = @()
    $lines += ('you are seat ' + ($Seat + 1) + ' (' + $(if ($white) { 'white' } else { 'black' }) + '); ' +
        $(if ([int]$State.turn -eq $Seat) { 'it is your move' } else { 'it is their move' }))
    $lines += (Get-ChessAscii -Board $board)
    $lines += ('castling rights: ' + $(if ([string]$State.castling) { [string]$State.castling } else { 'none' }))
    if ([string]$State.ep) { $lines += ('en passant target: ' + [string]$State.ep) }
    if ($inCheck) { $lines += 'YOUR KING IS IN CHECK - only moves that answer it are legal' }
    if ($State.last) { $lines += ('last move: seat ' + ([int]$State.last.seat + 1) + ' played ' + [string]$State.last.move) }
    $lines += ('legal moves for you: ' + $mine.Count)
    return ($lines -join "`n")
}

function Get-Board {
    param($State, [int]$Seat)

    $board = ConvertTo-ChessBoard $State.board
    # A PowerShell hashtable is case-insensitive, so 'K' and 'k' cannot be two keys.
    # U+2654 is the white king and the six white pieces are consecutive; black is six
    # later, in the same K Q R B N P order.
    $order = 'KQRBNP'
    function Get-Glyph([string]$Piece) {
        $i = $order.IndexOf($Piece.ToUpperInvariant())
        if ($i -lt 0) { return '' }
        $base = $(if ($Piece -ceq $Piece.ToUpperInvariant()) { 0x2654 } else { 0x265A })
        return [string][char]($base + $i)
    }
    $cells = @()
    for ($r = 0; $r -lt 8; $r++) {
        for ($f = 0; $f -lt 8; $f++) {
            $sq = $r * 8 + $f
            $piece = [string]$board[$sq]
            $name = ConvertTo-ChessSquare $sq
            $text = $(if ($piece) { Get-Glyph $piece } else { '' })
            $cls = $(if ((($r + $f) % 2) -eq 0) { 'light big' } else { 'dark big' })
            # The square, not the move: the page plays chess in two clicks (pick the
            # piece, then the square) from the legal list it already has. One move per
            # cell could only ever offer one of a queen's many destinations.
            $cells += [pscustomobject]@{ text = $text; cls = $cls; square = $name; move = ''; title = ($name + $(if ($piece) { ' ' + $piece } else { '' })) }
        }
    }
    # The leading comma keeps this a one-element array: without it PowerShell
    # unrolls the single panel and the page gets a bare object instead of a list.
    return ,@(
        @{ kind = 'grid'; title = ('board - ' + $(if ($Seat -eq 0) { 'you are white' } else { 'you are black' })); cols = 8; rows = 8; cells = @($cells) }
    )
}

function Get-Winner {
    param($State)

    if ([int]$State.winner -ge 0) { return [pscustomobject]@{ result = 'win'; seat = [int]$State.winner } }
    if ([bool]$State.drawn) { return [pscustomobject]@{ result = 'draw' } }
    $white = ([int]$State.turn -eq 0)
    $legal = @(Get-ChessLegal -State $State -White $white)
    if ($legal.Count) { return $null }
    $king = Find-ChessKing -Board (ConvertTo-ChessBoard $State.board) -White $white
    if ($king -ge 0 -and (Test-ChessAttacked -Board (ConvertTo-ChessBoard $State.board) -Sq $king -ByWhite (-not $white))) {
        return [pscustomobject]@{ result = 'win'; seat = (1 - [int]$State.turn) }
    }
    return [pscustomobject]@{ result = 'draw' }
}

function Get-Metrics {
    param($State)

    $values = @{ 'p' = 1; 'n' = 3; 'b' = 3; 'r' = 5; 'q' = 9; 'k' = 0 }
    $out = @()
    for ($seat = 0; $seat -lt [int]$State.players; $seat++) {
        $white = ($seat -eq 0)
        $material = 0
        $count = 0
        foreach ($p in (ConvertTo-ChessBoard $State.board)) {
            if (-not $p) { continue }
            $isWhite = (Test-ChessWhite -Piece $p)
            if ($isWhite -ne $white) { continue }
            $count++
            $key = ([string]$p).ToLowerInvariant()
            if ($values.ContainsKey($key)) { $material += [int]$values[$key] }
        }
        $out += [pscustomobject]@{ seat = $seat; pieces = $count; material = $material }
    }
    return @($out)
}

Export-ModuleMember -Function @(
    'New-GameState', 'Get-LegalMoves', 'Apply-Move', 'Get-SeatView', 'Get-Board', 'Get-Winner', 'Get-Metrics'
)
