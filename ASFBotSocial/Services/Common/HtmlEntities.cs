using System;
using System.Collections.Generic;
using System.Text;

namespace ASFBotSocial.Services;

/// <summary>
/// HTML entity decoder equivalent to System.Net.WebUtility.HtmlDecode for HTML 4 named entities and numeric
/// references. The official ASF build trims System.Net.WebUtility entirely, so the plugin cannot call it.
/// Unknown or malformed references are kept verbatim, like WebUtility does.
/// </summary>
internal static class HtmlEntities {
	private const int MaxEntityLength = 10;

	private static readonly string[] Latin1Names = [
		"nbsp", "iexcl", "cent", "pound", "curren", "yen", "brvbar", "sect", "uml", "copy", "ordf", "laquo", "not", "shy", "reg", "macr",
		"deg", "plusmn", "sup2", "sup3", "acute", "micro", "para", "middot", "cedil", "sup1", "ordm", "raquo", "frac14", "frac12", "frac34", "iquest",
		"Agrave", "Aacute", "Acirc", "Atilde", "Auml", "Aring", "AElig", "Ccedil", "Egrave", "Eacute", "Ecirc", "Euml", "Igrave", "Iacute", "Icirc", "Iuml",
		"ETH", "Ntilde", "Ograve", "Oacute", "Ocirc", "Otilde", "Ouml", "times", "Oslash", "Ugrave", "Uacute", "Ucirc", "Uuml", "Yacute", "THORN", "szlig",
		"agrave", "aacute", "acirc", "atilde", "auml", "aring", "aelig", "ccedil", "egrave", "eacute", "ecirc", "euml", "igrave", "iacute", "icirc", "iuml",
		"eth", "ntilde", "ograve", "oacute", "ocirc", "otilde", "ouml", "divide", "oslash", "ugrave", "uacute", "ucirc", "uuml", "yacute", "thorn", "yuml",
	];

	private static readonly string[] GreekUpperNames = [
		"Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa", "Lambda", "Mu", "Nu", "Xi", "Omicron", "Pi", "Rho", "", "Sigma",
		"Tau", "Upsilon", "Phi", "Chi", "Psi", "Omega",
	];

	private static readonly string[] GreekLowerNames = [
		"alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa", "lambda", "mu", "nu", "xi", "omicron", "pi", "rho", "sigmaf",
		"sigma", "tau", "upsilon", "phi", "chi", "psi", "omega",
	];

	private static readonly Dictionary<string, char> Named = BuildTable();

	internal static string Decode(string? value) {
		if (string.IsNullOrEmpty(value)) {
			return value ?? "";
		}

		int amp = value.IndexOf('&');

		if (amp < 0) {
			return value;
		}

		StringBuilder builder = new(value.Length);
		int copied = 0;

		while (amp >= 0) {
			int semi = -1;
			int limit = Math.Min(value.Length, amp + MaxEntityLength + 2);

			for (int i = amp + 1; i < limit; i++) {
				char c = value[i];

				if (c == ';') {
					semi = i;

					break;
				}

				if ((c == '&') || char.IsWhiteSpace(c)) {
					break;
				}
			}

			if ((semi > amp + 1) && TryDecodeEntity(value, amp + 1, semi, out string? decoded)) {
				builder.Append(value, copied, amp - copied).Append(decoded);
				copied = semi + 1;
				amp = semi + 1 < value.Length ? value.IndexOf('&', semi + 1) : -1;
			} else {
				amp = amp + 1 < value.Length ? value.IndexOf('&', amp + 1) : -1;
			}
		}

		if (copied == 0) {
			return value;
		}

		builder.Append(value, copied, value.Length - copied);

		return builder.ToString();
	}

	private static bool TryDecodeEntity(string value, int start, int end, out string? decoded) {
		decoded = null;

		if (value[start] == '#') {
			bool hex = (end > start + 1) && ((value[start + 1] == 'x') || (value[start + 1] == 'X'));
			int digitsStart = start + (hex ? 2 : 1);

			if ((digitsStart >= end) || (end - digitsStart > 8)) {
				return false;
			}

			int code = 0;

			for (int i = digitsStart; i < end; i++) {
				int digit = HexValue(value[i]);

				if ((digit < 0) || (!hex && (digit > 9))) {
					return false;
				}

				code = (code * (hex ? 16 : 10)) + digit;
			}

			if ((code <= 0) || (code > 0x10FFFF) || ((code >= 0xD800) && (code <= 0xDFFF))) {
				return false;
			}

			decoded = char.ConvertFromUtf32(code);

			return true;
		}

		if (Named.TryGetValue(value.Substring(start, end - start), out char named)) {
			decoded = named.ToString();

			return true;
		}

		return false;
	}

	private static int HexValue(char c) => c switch {
		>= '0' and <= '9' => c - '0',
		>= 'a' and <= 'f' => c - 'a' + 10,
		>= 'A' and <= 'F' => c - 'A' + 10,
		_ => -1,
	};

	private static Dictionary<string, char> BuildTable() {
		Dictionary<string, char> table = new(StringComparer.Ordinal) {
			["quot"] = '"',
			["amp"] = '&',
			["apos"] = '\'',
			["lt"] = '<',
			["gt"] = '>',
			["OElig"] = '\u0152',
			["oelig"] = '\u0153',
			["Scaron"] = '\u0160',
			["scaron"] = '\u0161',
			["Yuml"] = '\u0178',
			["fnof"] = '\u0192',
			["circ"] = '\u02C6',
			["tilde"] = '\u02DC',
			["thetasym"] = '\u03D1',
			["upsih"] = '\u03D2',
			["piv"] = '\u03D6',
			["ensp"] = '\u2002',
			["emsp"] = '\u2003',
			["thinsp"] = '\u2009',
			["zwnj"] = '\u200C',
			["zwj"] = '\u200D',
			["lrm"] = '\u200E',
			["rlm"] = '\u200F',
			["ndash"] = '\u2013',
			["mdash"] = '\u2014',
			["lsquo"] = '\u2018',
			["rsquo"] = '\u2019',
			["sbquo"] = '\u201A',
			["ldquo"] = '\u201C',
			["rdquo"] = '\u201D',
			["bdquo"] = '\u201E',
			["dagger"] = '\u2020',
			["Dagger"] = '\u2021',
			["bull"] = '\u2022',
			["hellip"] = '\u2026',
			["permil"] = '\u2030',
			["prime"] = '\u2032',
			["Prime"] = '\u2033',
			["lsaquo"] = '\u2039',
			["rsaquo"] = '\u203A',
			["oline"] = '\u203E',
			["frasl"] = '\u2044',
			["euro"] = '\u20AC',
			["image"] = '\u2111',
			["weierp"] = '\u2118',
			["real"] = '\u211C',
			["trade"] = '\u2122',
			["alefsym"] = '\u2135',
			["larr"] = '\u2190',
			["uarr"] = '\u2191',
			["rarr"] = '\u2192',
			["darr"] = '\u2193',
			["harr"] = '\u2194',
			["crarr"] = '\u21B5',
			["lArr"] = '\u21D0',
			["uArr"] = '\u21D1',
			["rArr"] = '\u21D2',
			["dArr"] = '\u21D3',
			["hArr"] = '\u21D4',
			["forall"] = '\u2200',
			["part"] = '\u2202',
			["exist"] = '\u2203',
			["empty"] = '\u2205',
			["nabla"] = '\u2207',
			["isin"] = '\u2208',
			["notin"] = '\u2209',
			["ni"] = '\u220B',
			["prod"] = '\u220F',
			["sum"] = '\u2211',
			["minus"] = '\u2212',
			["lowast"] = '\u2217',
			["radic"] = '\u221A',
			["prop"] = '\u221D',
			["infin"] = '\u221E',
			["ang"] = '\u2220',
			["and"] = '\u2227',
			["or"] = '\u2228',
			["cap"] = '\u2229',
			["cup"] = '\u222A',
			["int"] = '\u222B',
			["there4"] = '\u2234',
			["sim"] = '\u223C',
			["cong"] = '\u2245',
			["asymp"] = '\u2248',
			["ne"] = '\u2260',
			["equiv"] = '\u2261',
			["le"] = '\u2264',
			["ge"] = '\u2265',
			["sub"] = '\u2282',
			["sup"] = '\u2283',
			["nsub"] = '\u2284',
			["sube"] = '\u2286',
			["supe"] = '\u2287',
			["oplus"] = '\u2295',
			["otimes"] = '\u2297',
			["perp"] = '\u22A5',
			["sdot"] = '\u22C5',
			["lceil"] = '\u2308',
			["rceil"] = '\u2309',
			["lfloor"] = '\u230A',
			["rfloor"] = '\u230B',
			["lang"] = '\u2329',
			["rang"] = '\u232A',
			["loz"] = '\u25CA',
			["spades"] = '\u2660',
			["clubs"] = '\u2663',
			["hearts"] = '\u2665',
			["diams"] = '\u2666',
		};

		for (int i = 0; i < Latin1Names.Length; i++) {
			table[Latin1Names[i]] = (char) (0xA0 + i);
		}

		for (int i = 0; i < GreekUpperNames.Length; i++) {
			if (GreekUpperNames[i].Length > 0) {
				table[GreekUpperNames[i]] = (char) (0x391 + i);
			}
		}

		for (int i = 0; i < GreekLowerNames.Length; i++) {
			table[GreekLowerNames[i]] = (char) (0x3B1 + i);
		}

		return table;
	}
}
