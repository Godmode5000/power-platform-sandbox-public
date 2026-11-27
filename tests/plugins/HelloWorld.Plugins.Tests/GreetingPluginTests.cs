using System;
using HelloWorld.Plugins;
using Microsoft.Xrm.Sdk;
using Moq;
using Xunit;

namespace HelloWorld.Plugins.Tests
{
    /// <summary>Adapter tests: Dataverse services are mocked with Moq, no environment needed.</summary>
    public class GreetingPluginTests
    {
        private static (IServiceProvider Provider, Mock<ITracingService> Tracing) CreateServices(ParameterCollection inputs)
        {
            var context = new Mock<IPluginExecutionContext>();
            context.Setup(c => c.InputParameters).Returns(inputs);
            var tracing = new Mock<ITracingService>();
            var provider = new Mock<IServiceProvider>();
            provider.Setup(p => p.GetService(typeof(IPluginExecutionContext))).Returns(context.Object);
            provider.Setup(p => p.GetService(typeof(ITracingService))).Returns(tracing.Object);
            return (provider.Object, tracing);
        }

        [Fact]
        public void Sets_greeting_on_target()
        {
            var target = new Entity(GreetingPlugin.TableName) { [GreetingPlugin.NameColumn] = "Ada" };
            var (provider, tracing) = CreateServices(new ParameterCollection { { "Target", target } });

            new GreetingPlugin().Execute(provider);

            Assert.Equal("Hello, Ada!", target[GreetingPlugin.GreetingColumn]);
            tracing.Verify(t => t.Trace(It.IsAny<string>(), It.IsAny<object[]>()), Times.Once);
        }

        [Fact]
        public void Uses_default_greeting_when_name_is_missing()
        {
            var target = new Entity(GreetingPlugin.TableName);
            var (provider, _) = CreateServices(new ParameterCollection { { "Target", target } });

            new GreetingPlugin().Execute(provider);

            Assert.Equal(GreetingBuilder.DefaultGreeting, target[GreetingPlugin.GreetingColumn]);
        }

        [Fact]
        public void Ignores_other_tables()
        {
            var target = new Entity("account") { [GreetingPlugin.NameColumn] = "Ada" };
            var (provider, _) = CreateServices(new ParameterCollection { { "Target", target } });

            new GreetingPlugin().Execute(provider);

            Assert.False(target.Contains(GreetingPlugin.GreetingColumn));
        }

        [Fact]
        public void Does_nothing_without_target()
        {
            var (provider, tracing) = CreateServices(new ParameterCollection());

            new GreetingPlugin().Execute(provider);

            tracing.Verify(t => t.Trace(It.IsAny<string>(), It.IsAny<object[]>()), Times.Never);
        }

        [Fact]
        public void Throws_when_service_provider_is_null()
        {
            Assert.Throws<ArgumentNullException>(() => new GreetingPlugin().Execute(null));
        }
    }
}
