"""Calculator - arithmetic a model can call instead of writing a shell command.

The Python port of modules\\calc\\calc.psm1. It is a parser, not eval(): an
expression from a model is untrusted text, and `1; Remove-Item ...` must be a
parse error rather than a command. Same grammar, same tool name, same answer
format as the PowerShell original so the swap is invisible.
"""

import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("calc", version="1.1", label="Calculator",
          description="Arithmetic without a shell: + - * / % ^, parentheses, unary minus, sqrt/abs/round/floor/ceil, and pi/e.")


def tokenize(text):
    """Numbers, names and the eight operators. Anything else is an error."""
    tokens = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch.isspace():
            i += 1
            continue
        if ch.isdigit() or ch == '.':
            start = i
            seen_dot = False
            while i < len(text):
                c = text[i]
                if c.isdigit():
                    i += 1
                    continue
                if c == '.' and not seen_dot:
                    seen_dot = True
                    i += 1
                    continue
                break
            raw = text[start:i]
            try:
                value = float(raw)
            except ValueError:
                raise ValueError("not a number: '%s'" % raw)
            tokens.append(("num", raw, value))
            continue
        if ch.isalpha():
            start = i
            while i < len(text) and (text[i].isalnum() or text[i] == '_'):
                i += 1
            tokens.append(("name", text[start:i].lower(), 0))
            continue
        if ch in '+-*/%^()':
            tokens.append(("op", ch, 0))
            i += 1
            continue
        raise ValueError("unexpected character '%s' - only numbers, + - * / %% ^ ( ), pi, e and sqrt/abs/round/floor/ceil are allowed" % ch)
    return tokens


class Parser:
    """expr -> term -> unary -> power -> primary. ^ is right-associative."""

    def __init__(self, tokens):
        self.tokens = tokens
        self.pos = 0
        self.depth = 0

    def peek(self):
        return self.tokens[self.pos] if self.pos < len(self.tokens) else None

    def take(self):
        t = self.peek()
        if t:
            self.pos += 1
        return t

    def primary(self):
        self.depth += 1
        if self.depth > 32:
            raise ValueError("expression is nested too deeply")
        try:
            t = self.take()
            if not t:
                raise ValueError("expression ended early")
            kind, text, value = t
            if kind == "num":
                return value
            if kind == "name":
                if text == "pi":
                    return math.pi
                if text == "e":
                    return math.e
                if text in ("sqrt", "abs", "round", "floor", "ceil"):
                    op = self.take()
                    if not op or op[1] != '(':
                        raise ValueError("%s needs parentheses, e.g. %s(9)" % (text, text))
                    v = self.expr()
                    close = self.take()
                    if not close or close[1] != ')':
                        raise ValueError("missing a closing )")
                    if text == "sqrt":
                        if v < 0:
                            raise ValueError("sqrt of a negative number")
                        return math.sqrt(v)
                    if text == "abs":
                        return abs(v)
                    if text == "round":
                        return float(round(v))
                    if text == "floor":
                        return float(math.floor(v))
                    return float(math.ceil(v))
                raise ValueError("unknown name '%s' - try pi, e, sqrt, abs, round, floor or ceil" % text)
            if text == '(':
                v = self.expr()
                close = self.take()
                if not close or close[1] != ')':
                    raise ValueError("missing a closing )")
                return v
            raise ValueError("unexpected '%s'" % text)
        finally:
            self.depth -= 1

    def unary(self):
        t = self.peek()
        if t and t[0] == "op" and t[1] in ('-', '+'):
            self.take()
            v = self.unary()
            return -v if t[1] == '-' else v
        return self.power()

    def power(self):
        base = self.primary()
        t = self.peek()
        if t and t[0] == "op" and t[1] == '^':
            self.take()
            return math.pow(base, self.unary())   # right-associative
        return base

    def term(self):
        v = self.unary()
        while True:
            t = self.peek()
            if not t or t[0] != "op" or t[1] not in '*/%':
                break
            self.take()
            r = self.unary()
            if t[1] == '*':
                v *= r
            elif t[1] == '/':
                if r == 0:
                    raise ValueError("division by zero")
                v /= r
            else:
                if r == 0:
                    raise ValueError("modulo by zero")
                v %= r
        return v

    def expr(self):
        v = self.term()
        while True:
            t = self.peek()
            if not t or t[0] != "op" or t[1] not in '+-':
                break
            self.take()
            r = self.term()
            v = v - r if t[1] == '-' else v + r
        return v


def evaluate(expression):
    if not expression or not expression.strip():
        raise ValueError("expression is empty")
    if len(expression) > 400:
        raise ValueError("expression is too long (400 characters max)")
    tokens = tokenize(expression)
    if not tokens:
        raise ValueError("expression is empty")
    if len(tokens) > 400:
        raise ValueError("expression has too many parts")
    p = Parser(tokens)
    result = p.expr()
    if p.pos < len(tokens):
        raise ValueError("unexpected '%s' after the expression ended" % tokens[p.pos][1])
    return result


def format_number(value):
    if math.isnan(value) or math.isinf(value):
        return str(value)
    rounded = round(value, 12)          # 12 significant digits, so 0.1+0.2 is 0.3
    if rounded == math.trunc(rounded) and abs(rounded) < 1e15:
        return str(int(rounded))
    return ("%.12f" % rounded).rstrip('0').rstrip('.')


@app.tool("calc", policy="allow",
          description="Evaluate arithmetic: + - * / % ^, parentheses, unary minus, sqrt/abs/round/floor/ceil, pi and e. Use it for sums instead of writing a shell command.",
          parameters={"type": "object",
                      "properties": {"expression": {"type": "string", "description": "e.g. (1200 * 1.2) / 3 or sqrt(2)^2"}},
                      "required": ["expression"]})
def t_calc(args):
    expression = str(args.get("expression") or "").strip()
    if not expression:
        return 'calc needs an expression, e.g. {"expression":"(1200 * 1.2) / 3"}'
    try:
        value = evaluate(expression)
    except Exception as exc:
        return "calc: " + str(exc)
    return expression + " = " + format_number(value)


if __name__ == "__main__":
    app.serve()
