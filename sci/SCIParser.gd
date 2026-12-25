class_name SCIParser
extends RefCounted
## The SCI0 text parser: Parse, Said and SetSynonyms. Ported from ScummVM
## engines/sci/parser (vocabulary.cpp, grammar.cpp, said.cpp) and
## engine/kparse.cpp.
##
## Words come from vocab 000 (each word has a class bit set and a word group),
## suffixes from vocab 901, and the grammar from vocab 900, a list of branches
## (games without vocab 000, such as Quest for Glory 2, use the SCI1 numbers:
## words 900 with zero-terminated names, grammar 901, suffixes 902; from SCI01
## on a word may have several [class, group] pairs, in `alts`, and the grammar
## tries each, as ScummVM's parseGNF)
## that is turned into Greibach normal form once (_build_gnf). Parse splits the
## input into words, applies synonyms and the pronoun reference, and runs the
## GNF rules over the words; the first rule that takes every word writes the
## parse tree. Said compiles the game's said spec (a byte string in the
## script) into a tree of the same shape and matches the two.

var _words_vocab := 0
var _branch_vocab := 900
var _suffix_vocab := 901
## Words are zero-terminated strings after 255 pointers (vocab 900)
var _sci1_words := false

const CLASS_PRONOUN = 0x08
const CLASS_NOUN = 0x10
const NUMBER_GROUP = 0xffd

const TREE_LAST_WORD_STORAGE = 0x140
const TREE_COMPARE_TYPE = 0x146
const TREE_COMPARE_GROUP = 0x14d
const TREE_FORCE_STORAGE = 0x154

# Rule tokens (grammar.cpp)
const T_OPAREN = 0xff000000
const T_CPAREN = 0xfe000000
const T_CLASS = 0x10000
const T_GROUP = 0x20000
const T_LEAF = 0x40000
const T_WORD = 0x80000
const T_NON_NT = T_OPAREN | T_CLASS | T_GROUP | T_LEAF | T_WORD
const T_TERMINAL = T_CLASS | T_GROUP

# Tree node types
const WORD_NODE = 4
const LEAF_NODE = 5
const BRANCH_NODE = 6

# Said spec tokens (said.cpp)
const S_COMMA = 0xF000
const S_SLASH = 0xF200
const S_PARENO = 0xF300
const S_PARENC = 0xF400
const S_BRACKETO = 0xF500
const S_BRACKETC = 0xF600
const S_LT = 0xF800
const S_GT = 0xF900
const S_TERM = 0xFF00
const WORD_NONE = 0x0ffe
const WORD_ANY = 0x0fff
const MAX_SAID_TOKENS = 128

const SAID_NO_MATCH = 0
const SAID_FULL_MATCH = 1
const SAID_PARTIAL_MATCH = 2

const LOWER_HIGH = {0x80: 0x87, 0x8e: 0x84, 0x8f: 0x86, 0x90: 0x82, 0x92: 0x91,
	0x99: 0x94, 0x9a: 0x81, 0xa5: 0xa4}

class PNode:
	var type := BRANCH_NODE
	var value := 0
	var left: PNode = null
	var right: PNode = null

class Rule:
	var id := 0
	var first := 0 # index of the first terminal or non-terminal
	var specials := 0 # number of terminals and non-terminals
	var data := PackedInt64Array()

	func copy() -> Rule:
		var r = Rule.new()
		r.id = id
		r.first = first
		r.specials = specials
		r.data = data.duplicate()
		return r

	func key() -> String:
		return "%d,%d,%d:%s" % [id, first, specials, str(data)]

## An ordered rule list without duplicates
class RuleList:
	var rules: Array = []
	var _keys := {}

	func add(r: Rule) -> void:
		if r == null or r.data.is_empty():
			return
		var k = r.key()
		if _keys.has(k):
			return
		_keys[k] = true
		rules.append(r)

	func size() -> int:
		return rules.size()

var vm: SCIVM
var valid := false # the vocabulary and grammar loaded
var words := {} # word -> [class, group] (the first pair)
var alts := {} # word -> all its [class, group] pairs, when it has more than one (SCI01)
var suffixes: Array = [] # [alt suffix, result class, word suffix, class mask]
var branches: Array = [] # [id, PackedInt32Array data (10)]
var rules: Array = [] # GNF rules
var _rules_by_id := {}
var synonyms: Array = [] # [group, replacement]

var parser_event := 0
var parser_valid := false
var parse_tree: PNode = null
var pronoun_ref := 0x1000
var _parser_ptr := 0
## Log every Said check with its result
var trace := false

var _nodes: Array = []
var _pos := 0

func _init(machine: SCIVM) -> void:
	vm = machine
	var t0 = Time.get_ticks_msec()
	if _load_words() and _load_branches():
		_load_suffixes()
		rules = _build_gnf()
		for r in rules:
			if not _rules_by_id.has(r.id):
				_rules_by_id[r.id] = []
			_rules_by_id[r.id].append(r)
		valid = not rules.is_empty()
		print("[SCI] Parser: %d words, %d suffixes, %d branches, %d rules (%d ms)" % [
			words.size(), suffixes.size(), branches.size(), rules.size(), Time.get_ticks_msec() - t0])

# --- vocabulary (vocabulary.cpp) ------------------------------------------------

func _load_words() -> bool:
	var d = vm.res.read_sci(SCIResources.TYPE_VOCAB, 0)
	if d.is_empty():
		_words_vocab = 900
		_branch_vocab = 901
		_suffix_vocab = 902
		_sci1_words = true
		d = vm.res.read_sci(SCIResources.TYPE_VOCAB, 900)
	elif d.size() >= 52:
		# all alphabet offsets 0: SCI01 words in vocab 000 (ScummVM's "in disguise")
		_sci1_words = true
		for i in 26:
			if d.decode_u16(i * 2) != 0:
				_sci1_words = false
				break
	var multi = vm.split_scripts or _sci1_words
	var seeker = 510 if _sci1_words else 52
	if d.size() < seeker:
		return false
	var buf = PackedByteArray()
	buf.resize(256)
	while seeker < d.size():
		var n = d[seeker]
		seeker += 1
		var c = 0
		while true:
			if seeker >= d.size() or n >= 255:
				return not words.is_empty()
			c = d[seeker]
			seeker += 1
			if _sci1_words:
				if c == 0:
					break
				buf[n] = c
			else:
				buf[n] = c & 0x7f
			n += 1
			if not _sci1_words and c >= 0x80:
				break
		if seeker + 3 > d.size():
			break
		var w = buf.slice(0, n).get_string_from_ascii()
		var b = d[seeker + 1]
		var pair = [(d[seeker] << 4) | (b >> 4), d[seeker + 2] | ((b & 0x0f) << 8)]
		if multi and words.has(w):
			if not alts.has(w):
				alts[w] = [words[w]]
			alts[w].append(pair)
		else:
			words[w] = pair
		seeker += 3
	return not words.is_empty()

func _cstr(d: PackedByteArray, p: int) -> String:
	var s = ""
	while p < d.size() and d[p] != 0:
		s += String.chr(d[p])
		p += 1
	return s

func _load_suffixes() -> void:
	var d = vm.res.read_sci(SCIResources.TYPE_VOCAB, _suffix_vocab)
	var seeker = 1
	while seeker < d.size() - 1 and d[seeker + 1] != 0xff:
		var alt = _cstr(d, seeker)
		seeker += alt.length() + 1
		if seeker + 2 > d.size():
			break
		var result_class = (d[seeker] << 8) | d[seeker + 1]
		if result_class >= 0x8000:
			result_class -= 0x10000
		seeker += 3 # the class, then the next string's leading '*'
		if seeker >= d.size():
			break
		var word = _cstr(d, seeker)
		seeker += word.length() + 1
		if seeker + 2 > d.size():
			break
		var mask = (d[seeker] << 8) | d[seeker + 1]
		seeker += 3
		suffixes.append([alt, result_class, word, mask])

func _load_branches() -> bool:
	var d = vm.res.read_sci(SCIResources.TYPE_VOCAB, _branch_vocab)
	var n = d.size() / 20
	for i in n:
		var b = i * 20
		var data = PackedInt32Array()
		data.resize(10)
		for k in 9:
			data[k] = d.decode_u16(b + 2 + 2 * k)
		branches.append([d.decode_s16(b), data])
	if not branches.is_empty() and branches[-1][0] == 0:
		branches.pop_back()
	return not branches.is_empty()

## The [class, group] pairs of a lowercased word (one, or more in SCI01), or [] if it is unknown
func lookup_word(word: String) -> Array:
	var temp = word.replace("-", "")
	if words.has(temp):
		return _pairs(temp)
	for s in suffixes:
		var alt: String = s[0]
		if alt.length() <= word.length() and word.ends_with(alt):
			var w2 = word.substr(0, word.length() - alt.length()) + s[2]
			if words.has(w2):
				var out = []
				for p in _pairs(w2):
					if p[0] & s[3]:
						out.append([s[1], p[1]])
				if not out.is_empty():
					return out
	if temp.is_valid_int() and int(temp) >= 0:
		return [[CLASS_NOUN << 4, NUMBER_GROUP]]
	return []

func _pairs(w: String) -> Array:
	var out = []
	for p in alts.get(w, [words[w]]):
		out.append(p.duplicate())
	return out

## Split a sentence into words, each a list of [class, group] pairs, or the unknown word as a String
func tokenize(sentence: PackedByteArray):
	var out = []
	var cur = ""
	for i in sentence.size() + 1:
		var c = sentence[i] if i < sentence.size() else 0
		var alnum = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5a) or (c >= 0x61 and c <= 0x7a)
		if alnum or (c == 0x2d and cur != "") or c >= 0x80:
			if c >= 0x41 and c <= 0x5a:
				c += 0x20
			c = LOWER_HIGH.get(c, c)
			cur += String.chr(c)
		elif c == 0x20 or c == 0:
			if cur != "":
				var r = lookup_word(cur)
				if r.is_empty():
					return cur
				out.append(r)
			cur = ""
		if c == 0:
			break
	return out

# --- grammar (grammar.cpp) ------------------------------------------------------

func _terminal(r: Rule) -> int:
	var t = r.data[r.first] if r.first < r.data.size() else 0
	return t if t & T_TERMINAL else 0

func _build_rule(branch: Array) -> Rule:
	var d: PackedInt32Array = branch[1]
	var tokens = 0
	var tokenpos = 0
	while tokenpos < 10 and d[tokenpos]:
		var type = d[tokenpos]
		tokenpos += 2
		if type == TREE_COMPARE_TYPE or type == TREE_COMPARE_GROUP or type == TREE_FORCE_STORAGE:
			tokens += 1
		elif type > TREE_LAST_WORD_STORAGE:
			tokens += 5
		else:
			return null
	var r = Rule.new()
	r.id = branch[0]
	r.specials = tokenpos >> 1
	r.first = 0
	for i in range(0, tokenpos, 2):
		var type = d[i]
		var value = d[i + 1]
		if type == TREE_COMPARE_TYPE:
			r.data.append(value | T_CLASS)
		elif type == TREE_COMPARE_GROUP:
			r.data.append(value | T_GROUP)
		elif type == TREE_FORCE_STORAGE:
			r.data.append(value | T_WORD)
		else:
			r.data.append(T_OPAREN)
			r.data.append(type | T_LEAF)
			r.data.append(value | T_LEAF)
			if i == 0:
				r.first = r.data.size()
			r.data.append(value)
			r.data.append(T_CPAREN)
	return r

## turkey with its first non-terminal replaced by stuffing, if their ids match
func _insert(turkey: Rule, stuffing: Rule) -> Rule:
	var firstnt = turkey.first
	var n = turkey.data.size()
	while firstnt < n and turkey.data[firstnt] & T_NON_NT:
		firstnt += 1
	if firstnt == n or turkey.data[firstnt] != stuffing.id:
		return null
	var r = Rule.new()
	r.id = turkey.id
	r.specials = turkey.specials + stuffing.specials - 1
	r.first = firstnt + stuffing.first
	r.data = turkey.data.slice(0, firstnt)
	r.data.append_array(stuffing.data)
	r.data.append_array(turkey.data.slice(firstnt + 1))
	return r

## The rule with its first special matched against a word, or null
func _satisfy(rule: Rule, word: Array) -> Rule:
	if rule.specials == 0:
		return null
	var dep = rule.data[rule.first]
	if not ((dep & T_CLASS and (dep & 0xffff) & word[0]) or (dep & T_GROUP and (dep & 0xffff) & word[1])):
		return null
	var r = rule.copy()
	r.data[rule.first] = T_WORD | word[1]
	r.specials -= 1
	r.first = 0
	if r.specials:
		for i in range(rule.first, r.data.size()):
			var t = r.data[i]
			if not (t & T_NON_NT) or (t & T_TERMINAL):
				r.first = i
				break
	return r

func _build_gnf() -> Array:
	var all = RuleList.new()
	for i in range(1, branches.size()): # branch 0 is the start rule
		var r = _build_rule(branches[i])
		if r == null:
			printerr("[SCI] Parser: bad grammar branch %d" % i)
			return []
		all.add(r)
	# the list splits at the first terminal rule after the head (as ScummVM)
	var k = 1
	while k < all.size() and _terminal(all.rules[k]) == 0:
		k += 1
	var ntlist = all.rules.slice(0, k)
	var new_t = RuleList.new()
	for r in all.rules.slice(k):
		new_t.add(r)
	var tlist = RuleList.new()
	var iterations = 0
	while true:
		var nn = RuleList.new()
		for nt in ntlist:
			for t in new_t.rules:
				nn.add(_insert(nt, t))
		for r in new_t.rules:
			tlist.add(r)
		new_t = nn
		iterations += 1
		if nn.size() == 0 or iterations >= 30:
			break
	return tlist.rules

## Runs the grammar over the words and writes parse_tree; false if no rule fits
func _parse_gnf(sentence: Array) -> bool:
	var start_id = branches[0][1][1]
	var work = RuleList.new()
	for r in _rules_by_id.get(start_id, []):
		work.add(r)
	var n = sentence.size()
	for wi in n:
		var reduced = RuleList.new()
		for r in work.rules:
			if r.specials <= n - wi:
				for pair in sentence[wi]:
					reduced.add(_satisfy(r, pair))
		if reduced.size() == 0:
			return false
		if wi + 1 < n:
			var nw = RuleList.new()
			for r in reduced.rules:
				if r.specials:
					for s in _rules_by_id.get(r.data[r.first], []):
						nw.add(_insert(r, s))
			work = nw
		else:
			work = reduced
		if work.size() == 0:
			return false
	_write_tree(work.rules[0])
	return true

func _node(i: int) -> PNode:
	while _nodes.size() <= i:
		_nodes.append(PNode.new())
	return _nodes[i]

func _new_branch() -> int:
	_pos += 1
	var n = _node(_pos)
	n.type = BRANCH_NODE
	n.left = null
	n.right = null
	return _pos

func _bpt_append(base: int, value: int) -> int:
	_pos += 1
	var l = _node(_pos)
	l.type = LEAF_NODE
	l.value = value
	l.right = null
	_node(base).left = l
	_node(base).right = _node(_new_branch())
	return _pos

func _bpt_terminate(base: int, value: int, type: int) -> int:
	var n = _node(base)
	n.type = type
	n.value = value
	n.right = null
	return _pos

func _bpt_append_word(base: int, value: int) -> int:
	var n = _node(base)
	n.type = WORD_NODE
	n.value = value
	n.right = _node(_new_branch())
	return _pos

func _write_subexpression(rule: Rule, rulepos: int, writepos: int) -> int:
	var size = rule.data.size()
	while true:
		var token = T_CPAREN
		if rulepos < size:
			token = rule.data[rulepos]
			rulepos += 1
		if token == T_CPAREN:
			break
		var next = rule.data[rulepos] if rulepos < size else T_CPAREN
		if token == T_OPAREN:
			var wp2 = _new_branch()
			_node(writepos).left = _node(wp2)
			rulepos = _write_subexpression(rule, rulepos, wp2)
			next = rule.data[rulepos] if rulepos < size else T_CPAREN
			if next != T_CPAREN:
				var wp = _new_branch()
				_node(writepos).right = _node(wp)
				writepos = wp
		elif token & T_LEAF:
			if next == T_CPAREN:
				writepos = _bpt_terminate(writepos, token & 0xffff, LEAF_NODE)
			else:
				writepos = _bpt_append(writepos, token & 0xffff)
		elif token & T_WORD:
			if next == T_CPAREN:
				writepos = _bpt_terminate(writepos, token & 0xffff, WORD_NODE)
			else:
				writepos = _bpt_append_word(writepos, token & 0xffff)
		else:
			printerr("[SCI] Parser: broken rule data")
			return rulepos
	return rulepos

func _write_tree(rule: Rule) -> void:
	_nodes = []
	var root = _node(0)
	root.type = BRANCH_NODE
	root.left = _node(1)
	root.right = _node(2)
	var n1 = _node(1)
	n1.type = LEAF_NODE
	n1.value = 0x141
	n1.right = null
	var n2 = _node(2)
	n2.type = BRANCH_NODE
	n2.left = null
	n2.right = null
	_pos = 2
	var temp = _bpt_append(2, branches[0][0])
	_write_subexpression(rule, 0, temp)
	parse_tree = root

# --- tree helpers ------------------------------------------------------------------

static func _major(n: PNode) -> int:
	if n == null or n.left == null or n.left.type == BRANCH_NODE:
		return -1
	return n.left.value

static func _minor(n: PNode) -> int:
	if n == null or n.right == null or n.right.left == null:
		return -1
	return n.right.left.value

static func _is_terminal(n: PNode) -> bool:
	return n != null and n.right != null and n.right.right != null and n.right.right.type != BRANCH_NODE

static func _children(n: PNode) -> PNode:
	return n.right.right if n != null and n.right != null else null

func _scan_for_major(tree: PNode, major: int) -> PNode:
	if tree == null or tree.right == null:
		return null
	if _is_terminal(tree):
		return tree if _major(tree) == major else null
	var ptr = tree.right
	while ptr.right != null:
		ptr = ptr.right
		if _major(ptr.left) == major:
			return ptr.left
	if major == 0x141:
		return null
	tree = _scan_for_major(tree, 0x141)
	if tree == null:
		return null
	return _scan_for_major(tree, major)

func _store_pronoun_reference() -> void:
	var ptr = _scan_for_major(parse_tree, 0x142)
	var guard = 0
	while ptr != null and not _is_terminal(ptr) and guard < 64:
		ptr = _scan_for_major(ptr, 0x141)
		guard += 1
	if ptr != null and _is_terminal(ptr):
		pronoun_ref = ptr.right.right.value

# --- said specs (said.cpp) ------------------------------------------------------

var _tokens: Array = []
var _tok := 0
var _nonempty := false
var _dontclaim := false

func _cur() -> int:
	return _tokens[_tok] if _tok < _tokens.size() else S_TERM

static func _leaf(v: int) -> PNode:
	var n = PNode.new()
	n.type = LEAF_NODE
	n.value = v
	return n

static func _branch(l: PNode = null, r: PNode = null) -> PNode:
	var n = PNode.new()
	n.left = l
	n.right = r
	return n

static func _attach_subtree(pos: PNode, major: int, minor: int, subtree: PNode) -> void:
	subtree.type = BRANCH_NODE
	subtree.left = _leaf(minor)
	pos.type = BRANCH_NODE
	pos.right = _branch(_branch(_leaf(major), subtree), null)

func _parse_word(parent: PNode) -> bool:
	var token = _cur()
	if token & 0x8000:
		return false
	_tok += 1
	var n = PNode.new()
	n.type = WORD_NODE
	n.value = token
	parent.right = n
	return true

func _parse_part(parent: PNode, major: int) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	var nn = _branch()
	_nonempty = true
	if _parse_slash(nn):
		_attach_subtree(parent, major, 0x14a, nn)
		return true
	elif _cur() == S_BRACKETO:
		_tok += 1
		if _parse_part(nn, major) and _cur() == S_BRACKETC:
			_tok += 1
			_attach_subtree(parent, 0x152, major, nn)
			return true
	if _cur() == S_SLASH:
		_tok += 1
		_nonempty = false
		return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_slash(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	if _cur() == S_SLASH:
		_tok += 1
		if _parse_expr(parent):
			return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_ref(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	var nn = _branch()
	var new_parent = parent
	if _cur() == S_LT:
		_tok += 1
		if _parse_list(nn):
			_attach_subtree(new_parent, 0x144, 0x14f, nn)
			new_parent = new_parent.right
			nn = _branch()
			if _parse_ref(nn):
				_attach_subtree(new_parent, 0x141, 0x144, nn)
			return true
	# not an "else if": "< [ ... ]" is parsed as "< ..."
	if _cur() == S_BRACKETO:
		_tok += 1
		if _parse_ref(nn) and _cur() == S_BRACKETC:
			_tok += 1
			_attach_subtree(parent, 0x152, 0x144, nn)
			return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_comma(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	if _cur() == S_COMMA:
		_tok += 1
		if _parse_list(parent):
			return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_list_entry(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	var nn = _branch()
	if _cur() == S_BRACKETO:
		_tok += 1
		if _parse_expr(nn) and _cur() == S_BRACKETC:
			_tok += 1
			_attach_subtree(parent, 0x152, 0x14c, nn)
			return true
	elif _cur() == S_PARENO:
		_tok += 1
		if _parse_expr(nn) and _cur() == S_PARENC:
			_tok += 1
			_attach_subtree(parent, 0x141, 0x14c, nn)
			return true
	elif _parse_word(nn):
		_attach_subtree(parent, 0x141, 0x153, nn)
		return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_list(parent: PNode) -> bool:
	if _parse_list_entry(parent):
		_parse_comma(parent.right)
		return true
	return false

func _parse_expr(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	var nn = _branch()
	var ret = false
	var new_parent = parent
	if _parse_list(nn):
		ret = true
		_attach_subtree(new_parent, 0x141, 0x14F, nn)
		new_parent = new_parent.right
	if _parse_ref(new_parent) or ret:
		return true
	_tok = cur_tok
	parent.right = cur_right
	return false

func _parse_spec(parent: PNode) -> bool:
	var cur_tok = _tok
	var cur_right = parent.right
	var nn = _branch()
	var ret = false
	var new_parent = parent
	if _parse_expr(nn):
		_attach_subtree(new_parent, 0x141, 0x149, nn)
		new_parent = new_parent.right
		ret = true
	if _parse_part(new_parent, 0x142):
		ret = true
		if _nonempty:
			new_parent = new_parent.right
		if _parse_part(new_parent, 0x143):
			if _nonempty:
				new_parent = new_parent.right
	if _cur() == S_GT:
		_tok += 1
		nn = _branch(null, _leaf(S_GT))
		_attach_subtree(new_parent, 0x14B, S_GT, nn)
	if ret:
		return true
	_tok = cur_tok
	parent.right = cur_right
	return false

## Compiles the said spec at a heap address; null if it doesn't parse
func _said_tree(addr: int) -> PNode:
	_tokens = []
	_tok = 0
	var p = addr
	while true:
		if p >= SCIVM.HEAP_END:
			return null
		var b = vm.heap[p]
		p += 1
		if b < 0xF0:
			_tokens.append((b << 8) | (vm.heap[p] if p < SCIVM.HEAP_END else 0))
			p += 1
		else:
			_tokens.append(b << 8)
		if b == 0xFF:
			break
		if _tokens.size() >= MAX_SAID_TOKENS:
			printerr("[SCI] Said spec is too long")
			return null
	var root = _branch(_leaf(0x141), _branch(_leaf(0x13f), null))
	if not _parse_spec(root.right) or _cur() != S_TERM:
		printerr("[SCI] Error while parsing a said spec at %04X" % addr)
		return null
	return root

func _match_trees(parse_t: PNode, said_t: PNode) -> int:
	if parse_t == null or said_t == null:
		return 0
	var in_paren = _minor(said_t) == 0x14F or _minor(said_t) == 0x150
	var in_bracket = _major(said_t) == 0x152
	var pm = _major(parse_t)
	var sm = _major(said_t)
	var ret = 0
	if pm != 0x141 and sm != 0x141 and sm != 0x152 and sm != pm:
		ret = -1
	elif _is_terminal(said_t) and _is_terminal(parse_t):
		var said_val = said_t.right.right.value
		if said_val == WORD_NONE:
			ret = -1
		elif said_val == WORD_ANY:
			ret = 1
		else:
			ret = -1
			var t = parse_t.right.right
			while t != null:
				if t.value == WORD_ANY or t.value == said_val:
					ret = 1
					break
				t = t.right
	elif _is_terminal(said_t):
		if pm == 0x141 or pm == sm:
			ret = _scan_parse_children(_children(parse_t), said_t)
		else:
			ret = 0
	elif _is_terminal(parse_t):
		if sm == 0x141 or sm == 0x152 or sm == pm:
			ret = _scan_said_children(parse_t, _children(said_t), in_paren)
		else:
			ret = 0
	elif sm != 0x141 and sm != 0x152 and sm != pm:
		ret = _scan_parse_children(_children(parse_t), said_t)
	else:
		ret = _scan_said_children(_children(parse_t), _children(said_t), in_paren)
	if in_bracket and ret == 0:
		ret = 1
	return ret

func _scan_said_children(parse_t: PNode, said_t: PNode, is_or: bool) -> int:
	var ret = 1
	while said_t != null:
		var child = said_t.left
		if child != null and _major(child) != 0x145:
			ret = _scan_parse_children(parse_t, child)
			if not is_or and ret != 1:
				break
			if is_or and ret == 1:
				break
		said_t = said_t.right
	return ret

func _scan_parse_children(parse_t: PNode, said_t: PNode) -> int:
	if _major(said_t) == 0x14B:
		_dontclaim = true
		return 1
	var in_paren = _minor(said_t) == 0x14F or _minor(said_t) == 0x150
	var in_bracket = _major(said_t) == 0x152
	var ret = 0
	if (_major(said_t) == 0x141 or _major(said_t) == 0x152) and not _is_terminal(said_t):
		ret = _scan_said_children(parse_t, _children(said_t), in_paren)
	elif parse_t != null and parse_t.left != null and parse_t.left.type == BRANCH_NODE:
		var sub = 0
		while parse_t != null:
			var child = parse_t.left
			if child != null and (_major(child) == _major(said_t) or _major(child) == 0x141):
				sub = _match_trees(child, said_t)
			if sub != 0:
				ret = sub
			if ret == 1:
				break
			parse_t = parse_t.right
	else:
		ret = _match_trees(parse_t, said_t)
	if in_bracket and ret == 0:
		ret = 1
	return ret

## A said spec as text, for debugging: words as a word with that group
func spec_text(addr: int) -> String:
	const OPS = {0xF0: ",", 0xF1: "&", 0xF2: "/", 0xF3: "(", 0xF4: ")", 0xF5: "[",
		0xF6: "]", 0xF7: "#", 0xF8: "<", 0xF9: ">"}
	var out = []
	var p = addr
	while p + 1 < SCIVM.HEAP_END and out.size() < MAX_SAID_TOKENS:
		var b = vm.heap[p]
		p += 1
		if b == 0xFF:
			break
		if b < 0xF0:
			var g = (b << 8) | vm.heap[p]
			p += 1
			var name = "%03x" % g
			for w in words:
				if words[w][1] == g:
					name = w
					break
			out.append(name)
		else:
			out.append(OPS.get(b, "?"))
	return " ".join(out)

func said(addr: int) -> int:
	if not parser_valid or parse_tree == null:
		return SAID_NO_MATCH
	var st = _said_tree(addr)
	if st == null:
		return SAID_NO_MATCH
	_dontclaim = false
	if _match_trees(parse_tree, st) != 1:
		return SAID_NO_MATCH
	return SAID_PARTIAL_MATCH if _dontclaim else SAID_FULL_MATCH

# --- kernel functions (kparse.cpp) ------------------------------------------------

func _sel(n: String) -> int:
	return vm.sel.get(n, -1)

func _claim(event: int, v: int) -> void:
	if event and _sel("claimed") >= 0:
		vm.set_prop(event, _sel("claimed"), v)

## Parse(string, event): 1 if the input was handled (parsed, or reported as bad)
func kParse(a: Array) -> int:
	var str_addr = a[0]
	var event = a[1] if a.size() > 1 else 0
	parser_event = event
	parser_valid = false
	if not valid:
		_claim(event, 1)
		return 0
	if _parser_ptr == 0:
		_parser_ptr = vm.alloc(64)
	var result = tokenize(vm.read_bytes(str_addr))
	if result is String:
		_claim(event, 1)
		var b = (result as String).to_ascii_buffer().slice(0, 63)
		vm.write_bytes(_parser_ptr, b)
		if _sel("wordFail") >= 0:
			vm.invoke(vm.game_object, _sel("wordFail"), [_parser_ptr, str_addr])
		return 1
	var sentence: Array = result
	if sentence.is_empty():
		_claim(event, 1)
		return 0
	for pairs in sentence:
		for w in pairs:
			for s in synonyms:
				if w[1] == s[0]:
					w[1] = s[1]
			if pronoun_ref != 0x1000 and w[0] & (CLASS_PRONOUN << 4):
				w[0] = CLASS_NOUN << 4
				w[1] = pronoun_ref
	if not _parse_gnf(sentence):
		_claim(event, 1)
		if _sel("syntaxFail") >= 0:
			vm.invoke(vm.game_object, _sel("syntaxFail"), [_parser_ptr, str_addr])
		return 1
	parser_valid = true
	_store_pronoun_reference()
	_claim(event, 0)
	return 1

## Said(spec): 1 if the last parsed input matches; a full match claims the event
func kSaid(a: Array) -> int:
	if a.is_empty() or a[0] == 0 or parser_event == 0:
		return 0
	if _sel("claimed") >= 0 and vm.get_prop(parser_event, _sel("claimed")) != 0:
		return 0
	var r = said(a[0])
	if trace:
		print("[SCI] Said %s -> %d" % [spec_text(a[0]), r])
	if r == SAID_NO_MATCH:
		return 0
	if r == SAID_FULL_MATCH:
		_claim(parser_event, 1)
	return 1

## SetSynonyms(set): the synonyms of the scripts of every object in the set
func kSetSynonyms(a: Array) -> int:
	synonyms = []
	if a.is_empty() or _sel("elements") < 0:
		return vm.acc
	var list = vm.get_prop(a[0], _sel("elements"))
	var node = vm.rw(list) if list else 0
	var guard = 0
	while node and guard < 1000:
		var obj = vm.rw(node + 6)
		var nr = vm.get_prop(obj, _sel("number"))
		var s = vm.scripts.get(nr)
		if s != null and s.has("synonyms"):
			var d: PackedByteArray = s.synonyms
			for i in d.size() / 4:
				synonyms.append([d.decode_u16(i * 4), d.decode_u16(i * 4 + 2)])
		node = vm.rw(node + 2)
		guard += 1
	if trace:
		print("[SCI] SetSynonyms: %d synonyms" % synonyms.size())
	return vm.acc
