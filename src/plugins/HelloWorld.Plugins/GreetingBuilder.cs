namespace HelloWorld.Plugins
{
    /// <summary>
    /// Business logic for the sample. Deliberately free of Dataverse types so it can
    /// be unit tested directly, on any runtime, without mocks.
    /// </summary>
    public static class GreetingBuilder
    {
        public const string DefaultGreeting = "Hello, world!";

        /// <summary>Builds the greeting text for a record name.</summary>
        public static string Build(string name)
        {
            var trimmed = (name ?? string.Empty).Trim();
            return trimmed.Length == 0 ? DefaultGreeting : "Hello, " + trimmed + "!";
        }
    }
}
