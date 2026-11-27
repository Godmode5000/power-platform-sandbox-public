using HelloWorld.Plugins;
using Xunit;

namespace HelloWorld.Plugins.Tests
{
    public class GreetingBuilderTests
    {
        [Theory]
        [InlineData("Ada", "Hello, Ada!")]
        [InlineData("  Ada  ", "Hello, Ada!")]
        [InlineData("", GreetingBuilder.DefaultGreeting)]
        [InlineData("   ", GreetingBuilder.DefaultGreeting)]
        [InlineData(null, GreetingBuilder.DefaultGreeting)]
        public void Build_returns_expected_greeting(string name, string expected)
        {
            Assert.Equal(expected, GreetingBuilder.Build(name));
        }
    }
}
