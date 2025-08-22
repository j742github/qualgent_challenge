"""
QualGent Android Agent Integration
Integrates with Google's agent-starter-pack for structured AI agent workflows
"""

import asyncio
import json
import logging
import time
from typing import Dict, Any, List, Optional, Tuple
from dataclasses import dataclass
from pathlib import Path

import openai
from langchain.schema import BaseMessage, HumanMessage, AIMessage, SystemMessage
from langchain.chat_models import ChatOpenAI
from langchain.prompts import ChatPromptTemplate
from langchain.output_parsers import PydanticOutputParser
from pydantic import BaseModel, Field

from .observability import get_logger, MetricsCollector
from .android_world_integration import AndroidWorldTaskExecutor

class AndroidAction(BaseModel):
    """Structured Android action representation"""
    action_type: str = Field(description="Type of action: tap, swipe, type, wait, screenshot, etc.")
    coordinates: Optional[Tuple[int, int]] = Field(default=None, description="Screen coordinates for tap/swipe")
    text: Optional[str] = Field(default=None, description="Text to input or search for")
    element_id: Optional[str] = Field(default=None, description="UI element identifier")
    duration: Optional[int] = Field(default=None, description="Duration for swipe or wait actions")
    direction: Optional[str] = Field(default=None, description="Direction for swipe: up, down, left, right")
    description: str = Field(description="Human readable description of the action")

class TaskPlan(BaseModel):
    """Structured task execution plan"""
    task_name: str = Field(description="Name of the task to execute")
    objective: str = Field(description="Clear objective description")
    actions: List[AndroidAction] = Field(description="Sequence of Android actions to perform")
    success_criteria: List[str] = Field(description="List of criteria that indicate task success")
    max_retries: int = Field(default=3, description="Maximum retry attempts")
    timeout_seconds: int = Field(default=180, description="Task timeout in seconds")

class ExecutionResult(BaseModel):
    """Task execution result structure"""
    success: bool = Field(description="Whether the task completed successfully")
    actions_executed: int = Field(description="Number of actions that were executed")
    duration: float = Field(description="Total execution time in seconds")
    error_message: Optional[str] = Field(default=None, description="Error message if failed")
    screenshots: List[str] = Field(default=[], description="Paths to screenshots taken during execution")
    metrics: Dict[str, Any] = Field(default={}, description="Additional metrics and data")

@dataclass
class AgentContext:
    """Agent execution context"""
    task_description: str
    device_info: Dict[str, Any]
    app_context: Optional[Dict[str, Any]] = None
    previous_actions: List[AndroidAction] = None
    execution_history: List[Dict[str, Any]] = None
    current_screenshot: Optional[str] = None

class QualGenAgent:
    """
    QualGent Android Automation Agent
    Uses agent-starter-pack patterns for structured AI-driven Android automation
    """
    
    def __init__(self, config: Dict[str, Any]):
        self.config = config
        self.logger = get_logger(__name__)
        self.metrics = MetricsCollector()
        
        # Initialize LLM
        self.llm = ChatOpenAI(
            model_name=config.get('model', 'gpt-4o-mini'),
            temperature=config.get('temperature', 0.1),
            max_tokens=config.get('max_tokens', 2000),
            request_timeout=config.get('timeout', 60)
        )
        
        # Output parsers
        self.plan_parser = PydanticOutputParser(pydantic_object=TaskPlan)
        self.action_parser = PydanticOutputParser(pydantic_object=AndroidAction)
        
        # AndroidWorld integration
        self.android_executor = AndroidWorldTaskExecutor()
        
        # Agent state
        self.execution_context: Optional[AgentContext] = None
        self.current_plan: Optional[TaskPlan] = None
        
        self._setup_prompts()

    def _setup_prompts(self):
        """Setup prompt templates for different agent operations"""
        
        # Task planning prompt
        self.planning_prompt = ChatPromptTemplate.from_messages([
            ("system", """You are an expert Android automation agent. Given a task description, create a detailed plan with specific Android actions.

Available Actions:
- tap: Tap at specific coordinates or UI elements
- swipe: Swipe in a direction (up, down, left, right)
- type: Input text into fields
- wait: Wait for elements or time
- screenshot: Take screenshot for verification
- scroll: Scroll to find elements
- back: Press back button
- home: Press home button
- app_launch: Launch specific application

Consider:
1. Start with taking a screenshot to understand current state
2. Break complex tasks into simple, atomic actions
3. Add verification steps (screenshots) after important actions
4. Include wait times for UI transitions
5. Handle potential error states with retries

Device Info: {device_info}
Current App Context: {app_context}

{format_instructions}"""),
            ("human", "Task: {task_description}")
        ])
        
        # Action refinement prompt
        self.refinement_prompt = ChatPromptTemplate.from_messages([
            ("system", """You are analyzing an Android automation execution. Based on the current screenshot and execution context, determine the next best action or if adjustments are needed.

Current Context:
- Task Objective: {objective}
- Actions Executed So Far: {executed_actions}
- Current Screenshot: {screenshot_path}
- Previous Results: {previous_results}

Provide either:
1. The next action to execute (if plan is on track)
2. An adjusted action (if current approach isn't working)
3. A stop signal (if task is complete or impossible)

{format_instructions}"""),
            ("human", "What should be the next action?")
        ])
        
        # Task completion verification prompt
        self.verification_prompt = ChatPromptTemplate.from_messages([
            ("system", """You are verifying Android task completion. Analyze the current state and determine if the task objective has been achieved.

Task Objective: {objective}
Success Criteria: {success_criteria}
Current Screenshot: {screenshot_path}
Actions Performed: {actions_performed}

Provide a clear assessment of:
1. Whether the task is complete
2. What evidence supports this conclusion
3. Any additional steps needed"""),
            ("human", "Has the task been completed successfully?")
        ])

    async def initialize(self):
        """Initialize the agent and its components"""
        try:
            self.logger.info("Initializing QualGent Android Agent")
            
            # Test LLM connection
            test_messages = [SystemMessage(content="Test connection")]
            await self.llm.agenerate([test_messages])
            
            # Initialize AndroidWorld executor
            await self.android_executor.initialize()
            
            self.logger.info("Agent initialization completed")
            return True
            
        except Exception as e:
            self.logger.error(f"Agent initialization failed: {e}")
            return False

    async def plan_task(self, task_description: str, context: AgentContext) -> Optional[TaskPlan]:
        """Generate a detailed task execution plan"""
        try:
            self.logger.info(f"Planning task: {task_description}")
            
            # Format prompt
            formatted_prompt = self.planning_prompt.format_messages(
                task_description=task_description,
                device_info=json.dumps(context.device_info, indent=2),
                app_context=json.dumps(context.app_context or {}, indent=2),
                format_instructions=self.plan_parser.get_format_instructions()
            )
            
            # Generate plan
            response = await self.llm.agenerate([formatted_prompt])
            plan_text = response.generations[0][0].text
            
            # Parse plan
            plan = self.plan_parser.parse(plan_text)
            
            self.logger.info(f"Generated plan with {len(plan.actions)} actions")
            self.metrics.increment_counter('plans_generated_total')
            
            return plan
            
        except Exception as e:
            self.logger.error(f"Task planning failed: {e}")
            self.metrics.increment_counter('planning_failures_total')
            return None

    async def execute_task(self, task_description: str, device_info: Dict[str, Any]) -> ExecutionResult:
        """Execute a complete Android automation task"""
        start_time = time.time()
        
        # Initialize context
        context = AgentContext(
            task_description=task_description,
            device_info=device_info,
            previous_actions=[],
            execution_history=[]
        )
        
        self.execution_context = context
        
        try:
            self.logger.info(f"Executing task: {task_description}")
            self.metrics.increment_counter('tasks_started_total')
            
            # Step 1: Generate execution plan
            plan = await self.plan_task(task_description, context)
            if not plan:
                return ExecutionResult(
                    success=False,
                    actions_executed=0,
                    duration=time.time() - start_time,
                    error_message="Failed to generate execution plan"
                )
            
            self.current_plan = plan
            
            # Step 2: Execute plan with adaptive adjustments
            result = await self._execute_plan_with_monitoring(plan, context)
            
            # Step 3: Final verification
            if result.success:
                verification_result = await self._verify_task_completion(plan, context)
                result.success = verification_result
            
            duration = time.time() - start_time
            result.duration = duration
            
            # Record metrics
            if result.success:
                self.metrics.increment_counter('tasks_completed_total')
            else:
                self.metrics.increment_counter('tasks_failed_total')
            
            self.metrics.record_histogram('task_duration_seconds', duration)
            
            self.logger.info(f"Task execution completed: success={result.success}, duration={duration:.1f}s")
            
            return result
            
        except Exception as e:
            self.logger.error(f"Task execution failed: {e}")
            return ExecutionResult(
                success=False,
                actions_executed=len(context.previous_actions),
                duration=time.time() - start_time,
                error_message=str(e)
            )

    async def _execute_plan_with_monitoring(self, plan: TaskPlan, context: AgentContext) -> ExecutionResult:
        """Execute plan with real-time monitoring and adjustments"""
        actions_executed = 0
        screenshots = []
        
        try:
            for i, action in enumerate(plan.actions):
                self.logger.info(f"Executing action {i+1}/{len(plan.actions)}: {action.description}")
                
                # Take screenshot before action (if not screenshot action)
                if action.action_type != "screenshot":
                    screenshot_path = await self.android_executor.take_screenshot()
                    screenshots.append(screenshot_path)
                    context.current_screenshot = screenshot_path
                
                # Execute action
                action_result = await self.android_executor.execute_action(action)
                actions_executed += 1
                
                # Record action in context
                context.previous_actions.append(action)
                context.execution_history.append({
                    'action': action.dict(),
                    'result': action_result,
                    'timestamp': time.time()
                })
                
                # Check if action failed
                if not action_result.get('success', True):
                    error_msg = action_result.get('error', 'Unknown error')
                    self.logger.warning(f"Action failed: {error_msg}")
                    
                    # Try to adapt and continue
                    adapted_action = await self._adapt_action(action, action_result, context)
                    if adapted_action:
                        self.logger.info("Attempting adapted action")
                        action_result = await self.android_executor.execute_action(adapted_action)
                        actions_executed += 1
                
                # Adaptive delay based on action type
                delay = self._get_action_delay(action)
                if delay > 0:
                    await asyncio.sleep(delay)
                
                # Check for early completion
                if i > 0 and i % 3 == 0:  # Check every 3 actions
                    if await self._check_early_completion(plan, context):
                        self.logger.info("Task completed early!")
                        break
            
            return ExecutionResult(
                success=True,
                actions_executed=actions_executed,
                duration=0,  # Will be set by caller
                screenshots=screenshots,
                metrics=self._collect_execution_metrics(context)
            )
            
        except Exception as e:
            self.logger.error(f"Plan execution failed: {e}")
            return ExecutionResult(
                success=False,
                actions_executed=actions_executed,
                duration=0,
                error_message=str(e),
                screenshots=screenshots
            )

    async def _adapt_action(self, failed_action: AndroidAction, failure_result: Dict[str, Any], context: AgentContext) -> Optional[AndroidAction]:
        """Adapt action based on failure"""
        try:
            self.logger.info("Adapting failed action using AI")
            
            formatted_prompt = self.refinement_prompt.format_messages(
                objective=self.current_plan.objective,
                executed_actions=json.dumps([a.dict() for a in context.previous_actions[-3:]], indent=2),
                screenshot_path=context.current_screenshot or "None",
                previous_results=json.dumps(failure_result, indent=2),
                format_instructions=self.action_parser.get_format_instructions()
            )
            
            response = await self.llm.agenerate([formatted_prompt])
            adapted_action_text = response.generations[0][0].text
            
            # Parse adapted action
            adapted_action = self.action_parser.parse(adapted_action_text)
            
            self.logger.info(f"Generated adapted action: {adapted_action.description}")
            return adapted_action
            
        except Exception as e:
            self.logger.error(f"Action adaptation failed: {e}")
            return None

    async def _verify_task_completion(self, plan: TaskPlan, context: AgentContext) -> bool:
        """Verify if the task has been completed successfully"""
        try:
            # Take final screenshot
            final_screenshot = await self.android_executor.take_screenshot()
            
            formatted_prompt = self.verification_prompt.format_messages(
                objective=plan.objective,
                success_criteria=json.dumps(plan.success_criteria),
                screenshot_path=final_screenshot,
                actions_performed=len(context.previous_actions)
            )
            
            response = await self.llm.agenerate([formatted_prompt])
            verification_text = response.generations[0][0].text.lower()
            
            # Simple verification logic (can be enhanced)
            is_complete = any(keyword in verification_text for keyword in ['complete', 'successful', 'achieved', 'done'])
            
            self.logger.info(f"Task completion verification: {is_complete}")
            return is_complete
            
        except Exception as e:
            self.logger.error(f"Task verification failed: {e}")
            return False

    async def _check_early_completion(self, plan: TaskPlan, context: AgentContext) -> bool:
        """Check if task might be completed early"""
        # This is a simplified check - can be enhanced with AI verification
        return False

    def _get_action_delay(self, action: AndroidAction) -> float:
        """Get appropriate delay after action"""
        delay_map = {
            'tap': 1.0,
            'swipe': 1.5,
            'type': 2.0,
            'app_launch': 3.0,
            'screenshot': 0.5,
            'wait': action.duration or 1.0
        }
        return delay_map.get(action.action_type, 1.0)

    def _collect_execution_metrics(self, context: AgentContext) -> Dict[str, Any]:
        """Collect execution metrics"""
        return {
            'total_actions': len(context.previous_actions),
            'action_types': [a.action_type for a in context.previous_actions],
            'screenshots_taken': len([a for a in context.previous_actions if a.action_type == 'screenshot']),
            'retries_used': 0,  # Can be enhanced to track retries
            'execution_path': [a.description for a in context.previous_actions]
        } 