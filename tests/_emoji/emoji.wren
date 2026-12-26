// Local fixture for the module-import test. It replaces the live
// gh:4lb0/emoji import that made the suite depend on GitHub at test time.
class Emoji {
  static star { "⭐" }
  static heart { "❤️" }
}
